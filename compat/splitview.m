// Split view items keep the limits they are given, also when they come back from being collapsed, and can have views at their top edge (macOS 26).
#import "sow.h"
#import <AppKit/NSLayoutGuide.h>
#import <AppKit/NSLayoutAnchor.h>

#define REPLACE(cls, sel, imp) do { Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel)); if (m) *(IMP *)&old_##imp = method_setImplementation(m, (IMP)imp); } while (0)

static char kLimits, kTop;
static void limit(NSSplitViewItem *i, NSView *host) {
    if (!host) return;
    NSArray *k = objc_getAssociatedObject(host, &kLimits);
    if (!k) {
        k = @[[host.widthAnchor constraintGreaterThanOrEqualToConstant:0], [host.widthAnchor constraintLessThanOrEqualToConstant:0]];
        for (NSLayoutConstraint *c in k) c.priority = 510;  // stronger than the item's hold on its length, weaker than the window's size
        objc_setAssociatedObject(host, &kLimits, k, OBJC_ASSOCIATION_RETAIN);
    }
    CGFloat v[2] = { i.minimumThickness, i.maximumThickness };
    for (int n = 0; n < 2; n++) { NSLayoutConstraint *c = k[n]; if (v[n] >= 0 && c.constant != v[n]) c.constant = v[n]; if (c.active != (v[n] >= 0 && !i.collapsed)) c.active = !c.active; }
}
@interface NSSplitViewItem (Host) - (NSView *)_existingHostView; @end
static NSView *(*old_hostView)(NSSplitViewItem *, SEL);
static NSView *hostView(NSSplitViewItem *self, SEL s) { NSView *v = old_hostView(self, s); limit(self, v); return v; }
static void (*old_setMin)(NSSplitViewItem *, SEL, CGFloat); static void setMin(NSSplitViewItem *self, SEL s, CGFloat v) { old_setMin(self, s, v); limit(self, self._existingHostView); }
static void (*old_setMax)(NSSplitViewItem *, SEL, CGFloat); static void setMax(NSSplitViewItem *self, SEL s, CGFloat v) { old_setMax(self, s, v); limit(self, self._existingHostView); }
static void (*old_hid)(NSSplitViewItem *, SEL, BOOL); static void hid(NSSplitViewItem *self, SEL s, BOOL v) { old_hid(self, s, v); limit(self, self._existingHostView); }

__attribute__((constructor)) static void install(void) {
    REPLACE("NSSplitViewItem", "_hostView", hostView);
    REPLACE("NSSplitViewItem", "setMinimumThickness:", setMin);
    REPLACE("NSSplitViewItem", "setMaximumThickness:", setMax);
    REPLACE("NSSplitViewItem", "_hostViewDidSetHidden:", hid);
}
