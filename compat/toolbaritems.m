// Toolbar items as on macOS: their sizes, their share of the bar, which ones a toolbar loads, the bar's height.
#import "fixes.h"

// Toolbar items: constraints on a view's own size beat its intrinsic size, and a change of them lays the toolbar out
// again.
@interface NSObject (Toolbar)
- (NSView *)_contentView;
- (NSSize)constrainedSize;
- (NSSize)_viewSize;
- (BOOL)_sizeFollowsView;
- (id)_view;
- (void)_toolbarSizeDidChangeFromOldHeight:(CGFloat)h;
- (void)_itemViewIntrinsicSizeDidChange:(id)item;
- (void)layoutFrameSizeWithWidth:(CGFloat)w;
@end

static NSSize (*old_viewSize)(id, SEL);

static NSSize measure(id self, SEL s) {
    NSSize size = old_viewSize(self, s);
    NSView *v = [self _contentView];
    BOOL width = NO, height = NO;
    for (NSLayoutConstraint *c in v.constraints) {
        if (c.firstItem == v && !c.secondItem && c.active) {
            width |= c.firstAttribute == NSLayoutAttributeWidth;
            height |= c.firstAttribute == NSLayoutAttributeHeight;
        }
    }
    if (!width && !height) return size;
    NSSize fitting = v.fittingSize;
    if (width && fitting.width > 0) size.width = fitting.width;
    if (height && fitting.height > 0) size.height = fitting.height;
    return size;
}

// One layout of the bar asks for the size of each item several times, and each answer solves the constraints of its
// views.
static CFMutableDictionaryRef measured;
static int measuring;

static NSSize viewSize(id self, SEL s) {
    if (![NSThread isMainThread]) return measure(self, s);
    if (!measured) measured = CFDictionaryCreateMutable(NULL, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    NSValue *known = (id)CFDictionaryGetValue(measured, self);
    if (known) return known.sizeValue;
    NSSize size = measure(self, s);
    if (measuring) CFDictionarySetValue(measured, self, [NSValue valueWithSize:size]);
    return size;
}

static void (*old_layoutItems)(NSView *, SEL, CGFloat, BOOL);

static void layoutItems(NSView *self, SEL s, CGFloat width, BOOL setFrame) {
    measuring++;
    @try {
        old_layoutItems(self, s, width, setFrame);
    } @finally {
        if (!--measuring && measured) CFDictionaryRemoveAllValues(measured);
    }
}

static void (*old_itemConstraints)(NSView *, SEL);

static void itemConstraints(NSView *self, SEL s) {
    old_itemConstraints(self, s);
    static char last;
    Ivar v = class_getInstanceVariable(object_getClass(self), "_toolbarItem");
    id item = v ? object_getIvar(self, v) : nil;
    if (!item || ![item _sizeFollowsView]) return;
    NSValue *was = objc_getAssociatedObject(self, &last), *is = [NSValue valueWithSize:[item _viewSize]];
    if ([is isEqual:was]) return;
    objc_setAssociatedObject(self, &last, is, OBJC_ASSOCIATION_RETAIN);
    if (was) [[item toolbar] _itemViewIntrinsicSizeDidChange:item];
}

// An item that wants a share of the window's width gets that, within its own limits, and may ask to be in the middle.
@implementation NSToolbarItem (Compat)
SOW_DOUBLE(preferredWidthRatio, setPreferredWidthRatio, 0)

- (BOOL)wantsToBeCentered {
    return [objc_getAssociatedObject(self, @selector(wantsToBeCentered)) boolValue];
}

- (void)setWantsToBeCentered:(BOOL)v {
    objc_setAssociatedObject(self, @selector(wantsToBeCentered), @(v), OBJC_ASSOCIATION_RETAIN);
    if (v && self.toolbar) self.toolbar.centeredItemIdentifier = self.itemIdentifier;
}

@end

static CGFloat (*old_expandWidth)(NSToolbarItem *, SEL, CGFloat);

static CGFloat expandWidth(NSToolbarItem *self, SEL s, CGFloat width) {
    CGFloat ratio = self.preferredWidthRatio, bar = NSWidth([[(id)self.toolbar _view] bounds]);
    return old_expandWidth(self, s,
                           ratio > 0 && bar > 0 ? MIN(width, MAX(self.minSize.width, floor(ratio * bar))) : width);
}

static void (*old_setItemToolbar)(NSToolbarItem *, SEL, NSToolbar *);

static void setItemToolbar(NSToolbarItem *self, SEL s, NSToolbar *t) {
    old_setItemToolbar(self, s, t);
    if (t && self.wantsToBeCentered) t.centeredItemIdentifier = self.itemIdentifier;
}

// The bar is as high as its highest item, also when that comes later.
static void (*old_insertItem)(NSView *, SEL, id, NSInteger);

static void insertItem(NSView *self, SEL s, id item, NSInteger i) {
    old_insertItem(self, s, item, i);
    CGFloat height = 0;
    for (id each in [[(id)self toolbar] items])
        if (![each isHidden]) height = MAX(height, [each constrainedSize].height);
    if (self.window && !(self.window.styleMask & NSWindowStyleMaskFullSizeContentView) && !self.hidden &&
        height > NSHeight(self.frame))
        [self.window _toolbarSizeDidChangeFromOldHeight:NSHeight(self.frame)];
}

// A toolbar's items are asked for as items to insert; only the customization palette gets copies to show. And
// toolbars with the same identifier follow each other's changes with items of their own, not when one of them just
// loads its items.
@interface NSToolbar (Items)
- (NSToolbarItem *)_itemForItemIdentifier:(NSString *)i willBeInsertedIntoToolbar:(BOOL)b;
- (void)_insertItem:(id)item atIndex:(NSInteger)i;
- (void)_removeItemAtIndex:(NSInteger)i;
@end

static int loadingItems;

static NSArray *itemsWithIdentifiers(NSToolbar *self, SEL s, NSArray *identifiers) {
    NSMutableArray *r = [NSMutableArray array];
    for (NSString *i in identifiers) {
        id item = [self _itemForItemIdentifier:i willBeInsertedIntoToolbar:YES];
        if (item) [r addObject:item];
    }
    return r;
}

static NSArray *allowedItems(NSToolbar *self, SEL s) {
    NSMutableArray *r = [NSMutableArray array];
    id d = self.delegate;
    for (NSString *i in [d toolbarAllowedItemIdentifiers:self]) {
        id item = [i hasPrefix:@"NSToolbar"] ? [self _itemForItemIdentifier:i willBeInsertedIntoToolbar:NO]
                                             : [d toolbar:self itemForItemIdentifier:i willBeInsertedIntoToolbar:NO];
        if (item) [r addObject:item];
    }
    return r;
}

static void (*old_loadDefaults)(id, SEL);

static void loadDefaults(id self, SEL s) {
    loadingItems++;
    old_loadDefaults(self, s);
    loadingItems--;
}

static void otherAdded(NSToolbar *self, SEL s, NSNotification *n) {
    NSToolbar *other = n.object;
    if (loadingItems || other == self || ![other.identifier isEqualToString:self.identifier]) return;
    NSInteger i = [n.userInfo[@"index"] integerValue];
    id item = [self _itemForItemIdentifier:[n.userInfo[@"item"] itemIdentifier] willBeInsertedIntoToolbar:YES];
    if (item && i <= self.items.count && self.items.count <= other.items.count) [self _insertItem:item atIndex:i];
}

static void otherRemoved(NSToolbar *self, SEL s, NSNotification *n) {
    NSToolbar *other = n.object;
    if (loadingItems || other == self || ![other.identifier isEqualToString:self.identifier]) return;
    NSInteger i = [n.userInfo[@"index"] integerValue];
    NSString *name = [n.userInfo[@"item"] itemIdentifier];
    if (i < self.items.count && [[self.items[i] itemIdentifier] isEqualToString:name]) [self _removeItemAtIndex:i];
}

// In a window whose content reaches under the toolbar, a change of toolbars (also in another window) put the bar
// above the window, and made the window taller: a browser window came back 52 points higher than it was left.
static void (*old_barSize)(NSWindow *, SEL, CGFloat);

static void barSize(NSWindow *self, SEL s, CGFloat was) {
    if (!(self.styleMask & NSWindowStyleMaskFullSizeContentView)) return old_barSize(self, s, was);
    if (!self.toolbar) return;
    [(id)self.toolbar layoutFrameSizeWithWidth:NSWidth(self.contentView.superview.bounds)];
    NSView *bar = [(id)self.toolbar _view];
    [bar setFrameOrigin:NSMakePoint(NSMinX(bar.frame), NSMaxY(self.contentView.frame) - NSHeight(bar.frame))];
}

// Safari checks its toolbar's buttons after every event, so with every turn of the wheel. Darling's drew themselves
// again, and with them the window, also when that changed nothing.
static void (*old_enableItem)(NSToolbarItem *, SEL, BOOL), (*old_enableControl)(NSControl *, SEL, BOOL),
    (*old_enableSegment)(NSSegmentedControl *, SEL, BOOL, NSInteger);

static void enableItem(NSToolbarItem *self, SEL s, BOOL on) {
    NSControl *v = (NSControl *)self.view;
    if (self.isEnabled != on || ([v respondsToSelector:@selector(isEnabled)] && v.isEnabled != on))
        old_enableItem(self, s, on);
}

static void enableControl(NSControl *self, SEL s, BOOL on) {
    if (self.isEnabled != on) old_enableControl(self, s, on);
}

static void enableSegment(NSSegmentedControl *self, SEL s, BOOL on, NSInteger i) {
    if ([self isEnabledForSegment:i] != on) old_enableSegment(self, s, on, i);
}

void SOWInstallToolbarItems(void) {
    static IMP old_itemsWithIdentifiers, old_allowedItems, old_otherAdded, old_otherRemoved;
    REPLACE("NSToolbar", "_itemsWithIdentifiers:", itemsWithIdentifiers);
    REPLACE("NSToolbar", "_allowedToolbarItems", allowedItems);
    REPLACE("NSToolbar", "loadDefaultItemsIfNeeded", loadDefaults);
    REPLACE("NSWindow", "_toolbarSizeDidChangeFromOldHeight:", barSize);
    REPLACE("NSToolbar", "toolbarWillAddItem:", otherAdded);
    REPLACE("NSToolbar", "toolbarDidRemoveItem:", otherRemoved);
    REPLACE("NSToolbarItem", "_expandWidth:", expandWidth);
    REPLACE("NSToolbarItem", "_setToolbar:", setItemToolbar);
    REPLACE("NSToolbarItem", "setEnabled:", enableItem);
    REPLACE("NSControl", "setEnabled:", enableControl);
    REPLACE("NSSegmentedControl", "setEnabled:forSegment:", enableSegment);
    REPLACE("NSToolbarItem", "_viewSize", viewSize);
    REPLACE("NSToolbarView", "layoutViewsWithWidth:setFrame:", layoutItems);
    REPLACE("NSToolbarItemView", "updateConstraintsForSubtreeIfNeeded", itemConstraints);
    REPLACE("NSToolbarView", "_insertItem:atIndex:", insertItem);
}
