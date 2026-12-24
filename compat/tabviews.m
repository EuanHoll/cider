// Tab view controllers: each child view controller has a tab, also when only the child was added; the style with tabs
// shows them.
#import "sow.h"
#import <objc/message.h>

static void insertChild(NSTabViewController *self, SEL s, NSViewController *child, NSInteger i) {
    if (child.parentViewController == self) return; // the tab made below adds it a second time
    struct objc_super up = {self, [NSViewController class]};
    ((void (*)(struct objc_super *, SEL, id, NSInteger))objc_msgSendSuper)(&up, s, child, i);
    if (child && ![self tabViewItemForViewController:child]) {
        [self insertTabViewItem:[NSTabViewItem tabViewItemWithViewController:child]
                        atIndex:MIN(i, (NSInteger)self.tabViewItems.count)];
    }
}

static void (*old_setStyle)(NSTabViewController *, SEL, NSTabViewControllerTabStyle);

static void setStyle(NSTabViewController *self, SEL s, NSTabViewControllerTabStyle style) {
    old_setStyle(self, s, style);
    if (style != NSTabViewControllerTabStyleUnspecified) {
        self.tabView.tabViewType = style == NSTabViewControllerTabStyleSegmentedControlOnTop ? NSTopTabsBezelBorder
                                   : style == NSTabViewControllerTabStyleSegmentedControlOnBottom
                                       ? NSBottomTabsBezelBorder
                                       : NSNoTabsNoBorder;
    }
}

// A tab's view follows the size of the tab view, also under constraints: then the tab view is at least as large as
// what is in the tab.
static void (*old_selectItem)(NSTabView *, SEL, NSTabViewItem *);

static void selectItem(NSTabView *self, SEL s, NSTabViewItem *item) {
    ((NSView *)item.view).autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    old_selectItem(self, s, item);
}

// Without tabs the box is the same as with them. Darling draws an old bevelled one.
@interface NSObject (TabView)
- (void)drawTabViewBoxInRect:(NSRect)r;
- (id)graphicsStyle;
- (NSRect)rectForBorder;
@end

static void (*old_draw)(NSTabView *, SEL, NSRect);

static void draw(NSTabView *self, SEL s, NSRect r) {
    if (self.tabViewType == NSNoTabsBezelBorder)
        [[(id)self graphicsStyle] drawTabViewBoxInRect:[(id)self rectForBorder]];
    else
        old_draw(self, s, r);
}

// A tab view without tabs and a split view with one side open draw nothing. Safari's are as large as the window, and
// Darling made, copied, uploaded and blended an empty picture of that size for each at every drawing. Their layers
// have none now.
static BOOL plainTabs(NSTabView *self, SEL s) { return self.tabViewType == NSNoTabsNoBorder && !self.drawsBackground; }

static BOOL plainSplit(NSSplitView *self, SEL s) {
    int open = 0;
    for (NSView *v in self.arrangedSubviews)
        open += !v.hidden && ![self isSubviewCollapsed:v];
    return open < 2;
}

static void nothing(NSView *self, SEL s) {
    if (self.layer.contents) self.layer.contents = nil;
}

__attribute__((constructor)) static void install(void) {
    // Inserting a tab adds its controller as a child: the controller has a tab by then.
    class_addMethod(objc_getClass("NSTabViewController"), @selector(insertChildViewController:atIndex:),
                    (IMP)insertChild, "v@:@q");
    REPLACE("NSTabViewController", "setTabStyle:", setStyle);
    REPLACE("NSTabView", "selectTabViewItem:", selectItem);
    REPLACE("NSTabView", "drawRect:", draw);
    class_addMethod(objc_getClass("NSTabView"), @selector(wantsUpdateLayer), (IMP)plainTabs, "B@:");
    class_addMethod(objc_getClass("NSTabView"), @selector(updateLayer), (IMP)nothing, "v@:");
    class_addMethod(objc_getClass("NSSplitView"), @selector(wantsUpdateLayer), (IMP)plainSplit, "B@:");
    class_addMethod(objc_getClass("NSSplitView"), @selector(updateLayer), (IMP)nothing, "v@:");
}
