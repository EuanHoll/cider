// The title bar of a browser window, which is one with the toolbar: its buttons, zooming, and what stands below it: the
// tab bar and other accessories, also those of the sidebar.
#import "look.h"

static BOOL (*old_noTitlebar)(NSWindow *, SEL, NSUInteger);

static BOOL noTitlebar(NSWindow *self, SEL s, NSUInteger mask) {
    return ((mask & NSWindowStyleMaskTitled) && unified(self)) || old_noTitlebar(self, s, mask);
}

static void tileWindow(NSWindow *);
static void (*old_setToolbar)(NSWindow *, SEL, NSToolbar *);

static void setToolbar(NSWindow *self, SEL s, NSToolbar *t) {
    BOOL was = unified(self);
    old_setToolbar(self, s, t);
    if (was != unified(self)) {
        [self _titlebarVisibilityChanged];
        tileWindow(self);
    }
}

static void (*old_windowButtons)(NSView *, SEL);

static void windowButtons(NSView *self, SEL s) {
    old_windowButtons(self, s);
    if (!unified(self.window)) return;
    for (int i = 0; i < 3; i++) {
        NSButton *b = [self.window standardWindowButton:i];
        if (b.superview != self) continue;
        [b setFrameOrigin:NSMakePoint(19 + 23 * i, NSMaxY(self.bounds) - BarHeight / 2 - NSHeight(b.frame) / 2)];
    }
}

// The green button, and a double click on the bar: out of full screen, else Windows' maximise and back. The Mac's own
// zoom makes a window as large as the page needs, which nobody on Windows expects, and Windows did not know of it:
// the window stayed as large when it was pulled away.
@interface NSObject (WindowSystem)
- (BOOL)zoomByWindowSystem;
- (BOOL)isZoomedByWindowSystem;
@end

@interface NSWindow (Platform)
- (id)platformWindow;
@end
static void (*old_zoom)(NSWindow *, SEL, id);

static void zoom(NSWindow *self, SEL s, id sender) {
    if (self.styleMask & NSWindowStyleMaskFullScreen) {
        [self toggleFullScreen:sender];
        return;
    }
    id p = [self platformWindow];
    if (![p respondsToSelector:@selector(zoomByWindowSystem)] || ![p zoomByWindowSystem]) old_zoom(self, s, sender);
}

static BOOL (*old_isZoomed)(NSWindow *, SEL);

static BOOL isZoomed(NSWindow *self, SEL s) {
    id p = [self platformWindow];
    return [p respondsToSelector:@selector(isZoomedByWindowSystem)] ? [p isZoomedByWindowSystem]
                                                                    : old_isZoomed(self, s);
}

static BOOL (*old_movesWindow)(NSView *, SEL, NSEvent *);

static BOOL movesWindow(NSView *self, SEL s, NSEvent *e) {
    if (!unified(self.window)) return old_movesWindow(self, s, e);
    NSView *hit = [self hitTest:e.locationInWindow];
    const char *c = hit ? object_getClassName(hit) : "";
    return self.window.movable && (hit == self || !strcmp(c, "NSToolbarView") || !strcmp(c, "NSToolbarItemView")) &&
           [self convertPoint:e.locationInWindow fromView:nil].y >= NSMaxY(self.bounds) - BarHeight;
}

// The content goes on below the bar, and what Safari adds to the title bar (its tab bar) comes under the toolbar.
static char hostKey, layoutKey, splitKey;
static NSHashTable *splitItems; // those of the split view that have something at their top: Safari's find bar

@interface NSObject (SplitAccessory)
- (BOOL)isHidden;
@end

static NSArray *accessories(NSWindow *w) {
    NSMutableArray *r = [NSMutableArray array];
    if (!unified(w)) return r;
    for (NSTitlebarAccessoryViewController *c in w.titlebarAccessoryViewControllers) {
        if (!c.hidden && c.layoutAttribute != NSLayoutAttributeLeft && c.layoutAttribute != NSLayoutAttributeRight)
            [r addObject:c];
    }
    for (NSSplitViewItem *i in splitItems) {
        if (i.viewController.isViewLoaded && i.viewController.view.window == w) {
            for (NSViewController *c in objc_getAssociatedObject(i, &splitKey))
                if (c.isViewLoaded && ![(id)c isHidden]) [r addObject:c];
        }
    }
    return r;
}

static NSSplitViewItem *splitOf(NSViewController *c) {
    for (NSSplitViewItem *i in splitItems)
        if ([objc_getAssociatedObject(i, &splitKey) containsObject:c]) return i;
    return nil;
}

// Covers only the sidebar, not the page
static BOOL inSidebar(NSViewController *c) {
    NSSplitViewItem *i = splitOf(c);
    return i && i.behavior == NSSplitViewItemBehaviorSidebar;
}

static CGFloat accessoryHeight(NSViewController *c) {
    NSNumber *n = objc_getAssociatedObject(c, &hostKey);
    if (!n) {
        n = @(NSHeight(c.view.frame) ?: c.view.fittingSize.height);
        objc_setAssociatedObject(c, &hostKey, n, OBJC_ASSOCIATION_RETAIN);
    }
    for (NSLayoutConstraint *l in c.view.constraints) {
        if (l.firstItem == c.view && !l.secondItem && l.firstAttribute == NSLayoutAttributeHeight &&
            l.relation == NSLayoutRelationEqual && l.active)
            return l.constant;
    }
    // The find bar and other banners grow from nothing
    CGFloat own = c.view.intrinsicContentSize.height;
    return own >= 0 ? own : n.doubleValue;
}

// views put into one that has a layer, but was in no window then, stay without: the sidebar's title did not show when
// it was opened again
@interface NSView (Layers)
- (void)_createLayersInTreeIfNeeded;
@end

@interface AccessoryHost : NSView
@end

@implementation AccessoryHost

- (void)drawRect:(NSRect)r {
    [barColor(self) set];
    NSRectFill(r);
}

@end

// The part gets its width later, without the window being tiled again: the sidebar opened by its shortcut had no
// title.
static void follow(NSSplitViewItem *i) {
    static char key;
    NSView *part = i.viewController.view;
    if (objc_getAssociatedObject(part, &key)) return;
    // The hash table says whether it is still there
    part.postsFrameChangedNotifications = YES;
    __unsafe_unretained NSSplitViewItem *item = i;
    id o = [NSNotificationCenter.defaultCenter
        addObserverForName:NSViewFrameDidChangeNotification
                    object:part
                     queue:nil
                usingBlock:^(NSNotification *n) {
                    NSView *v = n.object, *top = v.window.contentView;
                    if (!top || ![splitItems.allObjects containsObject:item]) return;
                    while (top.superview)
                        top = top.superview;
                    NSRect p = [top convertRect:v.bounds fromView:v];
                    if (NSWidth(p) < 40) return;
                    for (NSViewController *c in objc_getAssociatedObject(item, &splitKey)) {
                        if (c.isViewLoaded && [c.view.superview isKindOfClass:objc_getClass("AccessoryHost")]) {
                            NSView *host = c.view.superview;
                            NSRect f = host.frame;
                            if (NSMinX(f) == NSMinX(p) && NSWidth(f) == NSWidth(p)) continue;
                            f.origin.x = NSMinX(p);
                            f.size.width = NSWidth(p);
                            host.frame = f;
                            if (c.view.translatesAutoresizingMaskIntoConstraints) c.view.frame = host.bounds;
                        }
                    }
                }];
    objc_setAssociatedObject(part, &key, o, OBJC_ASSOCIATION_RETAIN);
}

// What stands at the top of a part, to move with it (splitview.m)
NSArray *SOWTitles(NSSplitViewItem *i) {
    NSMutableArray *r = [NSMutableArray array];
    for (NSViewController *c in objc_getAssociatedObject(i, &splitKey))
        if (c.isViewLoaded && [c.view.superview isKindOfClass:[AccessoryHost class]]) [r addObject:c.view.superview];
    return r;
}

extern void SOWExtraTop(NSView *, CGFloat); // safearea.m
extern void SOWSafeAreaChanged(NSWindow *);

// Tells each sidebar how much of its top is covered; -> whether that changed
static BOOL coverSidebars(NSWindow *w, NSArray *shown) {
    BOOL grew = NO;
    for (NSSplitViewItem *i in splitItems) {
        if (i.behavior == NSSplitViewItemBehaviorSidebar && i.viewController.isViewLoaded &&
            i.viewController.view.window == w) {
            CGFloat all = 0;
            for (NSViewController *c in shown)
                if (splitOf(c) == i) all += accessoryHeight(c);
            static char extra;
            NSNumber *n = objc_getAssociatedObject(i, &extra);
            if (n.doubleValue != all) {
                objc_setAssociatedObject(i, &extra, @(all), OBJC_ASSOCIATION_RETAIN);
                SOWExtraTop(i.viewController.view, all);
                grew = YES;
            }
        }
    }
    return grew;
}

static void dropUnusedHosts(NSView *self, NSArray *shown) {
    for (NSView *v in [[self.subviews copy] autorelease]) {
        if ([v isKindOfClass:[AccessoryHost class]]) {
            BOOL used = NO;
            for (NSViewController *c in shown)
                used |= c.view.superview == v;
            if (!used) [v removeFromSuperview];
        }
    }
}

// The place of a split view's part, to stand above it
static NSRect abovePart(NSRect f, NSView *self, NSSplitViewItem *i) {
    NSView *part = i.viewController.view;
    NSRect p = [self convertRect:part.bounds fromView:part];
    f.origin.x = NSMinX(p);
    f.size.width = NSWidth(p);
    // Not laid out yet: with no room its contents would make the whole layout fail
    if (NSWidth(p) < 40) {
        f.origin.x = -240;
        f.size.width = 240;
    }
    return f;
}

static void giveHost(NSView *v, NSRect f) {
    AccessoryHost *host = [[[AccessoryHost alloc] initWithFrame:f] autorelease];
    host.wantsLayer = YES;
    [v removeFromSuperview];
    [host addSubview:v];
    [v _createLayersInTreeIfNeeded];
    if (v.translatesAutoresizingMaskIntoConstraints) {
        v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [v.leadingAnchor constraintEqualToAnchor:host.leadingAnchor],
            [v.widthAnchor constraintEqualToAnchor:host.widthAnchor],
            [v.topAnchor constraintEqualToAnchor:host.topAnchor],
            [v.heightAnchor constraintEqualToAnchor:host.heightAnchor]
        ]];
    }
}

static void (*old_tile)(NSView *, SEL, NSSize);

static void tile(NSView *self, SEL s, NSSize was) {
    old_tile(self, s, was);
    NSWindow *w = self.window;
    if (!unified(w)) return;
    NSView *content = w.contentView, *bar = [w.toolbar _view];
    while (content.superview && content.superview != self)
        content = content.superview;
    if (content.superview == self && (w.styleMask & NSWindowStyleMaskFullSizeContentView)) content.frame = self.bounds;
    CGFloat top = NSMaxY(self.bounds) - BarHeight, sidebar = -1;
    NSArray *shown = accessories(w);
    BOOL grew = coverSidebars(w, shown);
    dropUnusedHosts(self, shown);
    for (NSViewController *c in shown) {
        CGFloat h = accessoryHeight(c);
        BOOL side = inSidebar(c);
        if (side && sidebar < 0) sidebar = top;
        NSRect f = NSMakeRect(0, side ? (sidebar -= h) : (top -= h), NSWidth(self.bounds), h);
        NSView *v = c.view;
        NSSplitViewItem *i = splitOf(c);
        if (i) {
            f = abovePart(f, self, i);
            follow(i);
        }
        if (![v.superview isKindOfClass:[AccessoryHost class]]) giveHost(v, f);
        v.superview.frame = f;
        if (v.translatesAutoresizingMaskIntoConstraints) v.frame = v.superview.bounds;
        if (v.superview.superview != self) [self addSubview:v.superview positioned:NSWindowAbove relativeTo:content];
    }
    if (bar.superview == self && [self.subviews indexOfObjectIdenticalTo:bar] < [self.subviews
                                                                                    indexOfObjectIdenticalTo:content])
        [self addSubview:bar positioned:NSWindowAbove relativeTo:nil];
    NSNumber *height = @(NSMaxY(w.contentLayoutRect));
    if ([height isEqual:objc_getAssociatedObject(self, &layoutKey)] && !grew) return;
    [w willChangeValueForKey:@"contentLayoutRect"];
    objc_setAssociatedObject(self, &layoutKey, height, OBJC_ASSOCIATION_RETAIN);
    [w didChangeValueForKey:@"contentLayoutRect"];
    SOWSafeAreaChanged(w);
}

static NSRect (*old_layoutRect)(NSWindow *, SEL);

static NSRect layoutRect(NSWindow *self, SEL s) {
    if (!unified(self) || !(self.styleMask & NSWindowStyleMaskFullSizeContentView)) return old_layoutRect(self, s);
    CGFloat h = NSHeight(self.frame) - BarHeight;
    for (NSViewController *c in accessories(self)) {
        // Safari itself counts its banners
        if (c.view.intrinsicContentSize.height < 0 && !inSidebar(c)) h -= accessoryHeight(c);
    }
    return NSMakeRect(0, 0, NSWidth(self.frame), h);
}

static void tileWindow(NSWindow *w) {
    if (!unified(w)) return;
    NSView *v = w.contentView;
    while (v.superview)
        v = v.superview;
    tile(v, @selector(resizeSubviewsWithOldSize:), v.frame.size);
}

static void (*old_resized)(NSView *, SEL);

static void resized(NSView *self, SEL s) {
    old_resized(self, s);
    if ([self.superview isKindOfClass:[AccessoryHost class]] &&
        NSHeight(self.superview.frame) != self.intrinsicContentSize.height && self.intrinsicContentSize.height >= 0)
        tileWindow(self.window);
}

static void (*old_addAccessory)(NSWindow *, SEL, id), (*old_insertAccessory)(NSWindow *, SEL, id, NSInteger),
    (*old_removeAccessory)(NSWindow *, SEL, NSInteger), (*old_hideAccessory)(NSViewController *, SEL, BOOL);

static void addAccessory(NSWindow *self, SEL s, id c) {
    old_addAccessory(self, s, c);
    [c view];
    tileWindow(self);
}

static void insertAccessory(NSWindow *self, SEL s, id c, NSInteger i) {
    old_insertAccessory(self, s, c, i);
    [c view];
    tileWindow(self);
}

static void removeAccessory(NSWindow *self, SEL s, NSInteger i) {
    old_removeAccessory(self, s, i);
    tileWindow(self);
}

static void hideAccessory(NSViewController *self, SEL s, BOOL v) {
    old_hideAccessory(self, s, v);
    for (NSWindow *w in [NSApp windows])
        if ([w.titlebarAccessoryViewControllers indexOfObjectIdenticalTo:self] != NSNotFound) tileWindow(w);
}

// On the Mac an accessory has a parent as long as it is in a window. That is how Safari knows that its favourites bar
// shows, and how it takes it away.
static NSWindow *windowOf(NSViewController *c) {
    for (NSWindow *w in [NSApp windows])
        if ([w.titlebarAccessoryViewControllers indexOfObjectIdenticalTo:(id)c] != NSNotFound) return w;
    return nil;
}

static id accessoryParent(NSViewController *self, SEL s) {
    NSWindow *w = windowOf(self);
    if (!w) return nil;
    static char key;
    id p = objc_getAssociatedObject(w, &key);
    if (!p) {
        p = [[NSViewController new] autorelease];
        objc_setAssociatedObject(w, &key, p, OBJC_ASSOCIATION_RETAIN);
    }
    return p;
}

static void leaveWindow(NSViewController *self, SEL s) {
    NSWindow *w = windowOf(self);
    if (w) {
        [w removeTitlebarAccessoryViewControllerAtIndex:[w.titlebarAccessoryViewControllers
                                                            indexOfObjectIdenticalTo:(id)self]];
    }
}

// Darling has macOS 26's accessories of a split view's parts, but nothing that shows them.
static NSMutableArray *accessoriesOf(NSSplitViewItem *i) {
    NSMutableArray *a = objc_getAssociatedObject(i, &splitKey);
    if (a) return a;
    if (!splitItems) splitItems = [[NSHashTable weakObjectsHashTable] retain];
    [splitItems addObject:i];
    a = [NSMutableArray array];
    objc_setAssociatedObject(i, &splitKey, a, OBJC_ASSOCIATION_RETAIN);
    return a;
}

static void insertSplit(NSSplitViewItem *self, SEL s, NSViewController *c, NSInteger n) {
    NSMutableArray *a = accessoriesOf(self);
    [a insertObject:c atIndex:MIN(n, a.count)];
    tileWindow(self.viewController.view.window);
}

static void addSplit(NSSplitViewItem *self, SEL s, NSViewController *c) { insertSplit(self, s, c, NSIntegerMax); }

static NSArray *splitAccessories(NSSplitViewItem *self, SEL s) { return [[accessoriesOf(self) copy] autorelease]; }

static void removeSplit(NSSplitViewItem *self, SEL s, NSInteger n) {
    [accessoriesOf(self) removeObjectAtIndex:n];
    tileWindow(self.viewController.view.window);
}

static void leaveSplit(NSViewController *self, SEL s) {
    for (NSSplitViewItem *i in splitItems.allObjects) {
        if ([accessoriesOf(i) containsObject:self]) {
            [accessoriesOf(i) removeObject:self];
            tileWindow(i.viewController.view.window);
        }
    }
}

static void (*old_hideSplit)(NSViewController *, SEL, BOOL), (*old_setSplitView)(NSViewController *, SEL, NSView *);

static void retile(NSViewController *c) {
    for (NSSplitViewItem *i in splitItems)
        if ([accessoriesOf(i) containsObject:c]) tileWindow(i.viewController.view.window);
}

// Safari adds the accessory first
static void setSplitView(NSViewController *self, SEL s, NSView *v) {
    [self.isViewLoaded ? self.view : nil removeFromSuperview];
    old_setSplitView(self, s, v);
    objc_setAssociatedObject(self, &hostKey, nil, OBJC_ASSOCIATION_RETAIN);
    retile(self);
}

static void hideSplit(NSViewController *self, SEL s, BOOL v) {
    old_hideSplit(self, s, v);
    retile(self);
}

void SOWInstallTitleBar(void) {
    REPLACE("NSWindow", "zoom:", zoom);
    REPLACE("NSWindow", "isZoomed", isZoomed);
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
    class_addMethod(objc_getClass("NSSplitViewItemAccessoryViewController"), @selector(setView:),
                    class_getMethodImplementation([NSViewController class], @selector(setView:)), "v@:@");
    REPLACE("NSSplitViewItemAccessoryViewController", "setView:", setSplitView);
    Class item = [NSSplitViewItem class];
    class_addMethod(item, sel_registerName("addTopAlignedAccessoryViewController:"), (IMP)addSplit, "v@:@");
    class_addMethod(item, sel_registerName("insertTopAlignedAccessoryViewController:atIndex:"), (IMP)insertSplit,
                    "v@:@q");
    class_addMethod(item, sel_registerName("topAlignedAccessoryViewControllers"), (IMP)splitAccessories, "@@:");
    class_addMethod(item, sel_registerName("removeTopAlignedAccessoryViewControllerAtIndex:"), (IMP)removeSplit,
                    "v@:q");
    class_addMethod(objc_getClass("NSTitlebarAccessoryViewController"), @selector(parentViewController),
                    (IMP)accessoryParent, "@@:");
    class_addMethod(objc_getClass("NSTitlebarAccessoryViewController"), @selector(removeFromParentViewController),
                    (IMP)leaveWindow, "v@:");
    class_addMethod(objc_getClass("NSSplitViewItemAccessoryViewController"), @selector(removeFromParentViewController),
                    (IMP)leaveSplit, "v@:");
    REPLACE("NSView", "invalidateIntrinsicContentSize", resized);
}
