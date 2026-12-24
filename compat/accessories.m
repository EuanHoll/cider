// Views in a window's title bar beside its buttons (NSTitlebarAccessoryViewController). Darling keeps the controllers
// and shows nothing, so a window that a page opened, as for signing in with another site, didn't say whose page it
// showed: Safari puts the address there.
#import "sow.h"

static void place(NSWindow *w) {
    NSButton *zoom = [w standardWindowButton:NSWindowZoomButton] ?: [w standardWindowButton:NSWindowCloseButton];
    NSView *bar = zoom.superview;
    if (!bar || w.toolbar.visible) return;
    CGFloat left = NSMaxX(zoom.frame) + 8, right = NSWidth(bar.bounds) - 8, height = NSHeight(bar.bounds);
    for (NSTitlebarAccessoryViewController *c in w.titlebarAccessoryViewControllers) {
        if (c.layoutAttribute == NSLayoutAttributeBottom) continue;
        NSView *v = c.view;
        BOOL left_ = c.layoutAttribute == NSLayoutAttributeLeft || c.layoutAttribute == NSLayoutAttributeLeading;
        if (getenv("SOW_LOG")) {
            NSLog(@"[accessory] %@ at %ld frame %@ fits %@ hidden %d constraints %@", c, (long)c.layoutAttribute,
                  NSStringFromRect(v.frame), NSStringFromSize(v.fittingSize), c.hidden, v.constraints);
        }
        CGFloat want = v.fittingSize.width, width = MIN(want > 1 ? want : right - left, right - left);
        if (width < 20) continue;
        v.hidden = c.hidden;
        v.translatesAutoresizingMaskIntoConstraints = YES;
        v.autoresizingMask = left_ ? NSViewHeightSizable : NSViewMinXMargin | NSViewHeightSizable;
        v.frame = NSMakeRect(left_ ? left : right - width, 0, width, height);
        if (v.superview != bar) {
            [bar addSubview:v];
            [c viewDidAppear];
        }
        if (left_)
            left += width;
        else
            right -= width;
    }
}

static void (*old_add)(NSWindow *, SEL, id);

static void add(NSWindow *self, SEL s, NSTitlebarAccessoryViewController *c) {
    old_add(self, s, c);
    place(self);
}

static void (*old_insert)(NSWindow *, SEL, id, NSInteger);

static void insert(NSWindow *self, SEL s, NSTitlebarAccessoryViewController *c, NSInteger i) {
    old_insert(self, s, c, i);
    place(self);
}

static void (*old_removeAt)(NSWindow *, SEL, NSInteger);

static void removeAt(NSWindow *self, SEL s, NSInteger i) {
    NSArray *all = self.titlebarAccessoryViewControllers;
    NSTitlebarAccessoryViewController *c = i >= 0 && i < all.count ? [[all[i] retain] autorelease] : nil;
    old_removeAt(self, s, i);
    if (c.viewLoaded && [c.view.superview isKindOfClass:objc_getClass("NSTitlebarView")]) [c.view removeFromSuperview];
    place(self);
}

static void (*old_sized)(NSWindow *, SEL, NSRect, BOOL);

static void sized(NSWindow *self, SEL s, NSRect r, BOOL d) {
    old_sized(self, s, r, d);
    if (self.titlebarAccessoryViewControllers.count) place(self);
}

// The field's own text; what is to be seen is in a view in it, as in the large address field
static void nothing(NSView *self, SEL s, NSRect r) {}

__attribute__((constructor)) static void install(void) {
    if (getenv("SOW_SERVICE")) return;
    REPLACE("NSWindow", "addTitlebarAccessoryViewController:", add);
    REPLACE("NSWindow", "insertTitlebarAccessoryViewController:atIndex:", insert);
    REPLACE("NSWindow", "removeTitlebarAccessoryViewControllerAtIndex:", removeAt);
    REPLACE("NSWindow", "setFrame:display:", sized);
    Class field = objc_getClass("PopupWindowUnifiedField");
    if (field) class_addMethod(field, @selector(drawRect:), (IMP)nothing, "v48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16");
}
