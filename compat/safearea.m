// The safe area: what a window's bar covers of its content view, and the layout guide of a view's safe area (macOS 11).
#import "sow.h"
#import <AppKit/NSLayoutGuide.h>
#import <AppKit/NSLayoutAnchor.h>

#define REPLACE(cls, sel, imp) do { Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel)); if (m) *(IMP *)&old_##imp = method_setImplementation(m, (IMP)imp); } while (0)
@interface NSView (Insets) - (NSEdgeInsets)safeAreaInsets; @end

static NSEdgeInsets (*old_inherited)(NSView *, SEL);
static NSEdgeInsets inherited(NSView *self, SEL s) {
    NSWindow *w = self.window; NSView *frame = self.superview;
    if (!frame || frame.superview || !w || !(w.styleMask & NSWindowStyleMaskFullSizeContentView) || ![w.contentView isDescendantOf:self]) return old_inherited(self, s);
    return NSEdgeInsetsMake(MAX(0, NSMaxY(self.frame) - NSMaxY(w.contentLayoutRect)), 0, 0, 0);
}

static char kGuide, kSides, kScrolled;
static NSHashTable *guided;  // the views whose guide was asked for
static void sides(NSView *v, CGFloat c[4]) { NSEdgeInsets i = v.safeAreaInsets; c[0] = i.left; c[1] = -i.right; c[2] = i.top; c[3] = -i.bottom; }
@implementation NSView (SafeAreaGuide)
- (NSLayoutGuide *)safeAreaLayoutGuide {
    NSLayoutGuide *g = objc_getAssociatedObject(self, &kGuide); if (g) return g;
    g = [[NSLayoutGuide new] autorelease]; g.identifier = @"NSViewSafeAreaLayoutGuide"; [self addLayoutGuide:g]; CGFloat c[4]; sides(self, c);
    NSArray *k = @[[g.leftAnchor constraintEqualToAnchor:self.leftAnchor constant:c[0]], [g.rightAnchor constraintEqualToAnchor:self.rightAnchor constant:c[1]],
        [g.topAnchor constraintEqualToAnchor:self.topAnchor constant:c[2]], [g.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:c[3]]];
    [NSLayoutConstraint activateConstraints:k];
    objc_setAssociatedObject(self, &kGuide, g, OBJC_ASSOCIATION_RETAIN); objc_setAssociatedObject(self, &kSides, k, OBJC_ASSOCIATION_RETAIN);
    if (!guided) guided = [[NSHashTable weakObjectsHashTable] retain]; [guided addObject:self];
    return g;
}
@end
static NSHashTable *adjusted; static void inset(NSScrollView *);  // scroll views that keep clear of the bar
static void (*old_layoutWindow)(NSWindow *, SEL);
static void layoutWindow(NSWindow *self, SEL s) {
    old_layoutWindow(self, s); BOOL changed = NO;
    for (NSView *v in guided.allObjects) if (v.window == self) {
        NSArray *k = objc_getAssociatedObject(v, &kSides); CGFloat c[4]; sides(v, c);
        for (int i = 0; i < 4; i++) if ([k[i] constant] != c[i]) { [k[i] setConstant:c[i]]; changed = YES; }
    }
    if (changed) old_layoutWindow(self, s);
    for (NSScrollView *v in adjusted.allObjects) if (v.window == self) inset(v);
}
// A scroll view below the bar starts its content where the bar ends, and lets it go on underneath.
static void (*old_tileScroll)(NSScrollView *, SEL);
static void inset(NSScrollView *v) {
    if (!v.automaticallyAdjustsContentInsets || !v.window) return;
    if (!adjusted) adjusted = [[NSHashTable weakObjectsHashTable] retain]; [adjusted addObject:v];
    NSEdgeInsets now = v.contentInsets, want = v.safeAreaInsets; NSClipView *c = v.contentView; CGFloat y = NSMinY(c.bounds);
    if (!NSEdgeInsetsEqual(now, want)) v.contentInsets = want;
    // Until somebody scrolls it, it stays at the top.
    if (!c.documentView || !c.isFlipped || y == -want.top || (y != -now.top && (y > 0 || objc_getAssociatedObject(v, &kScrolled)))) return;
    [c scrollToPoint:NSMakePoint(NSMinX(c.bounds), -want.top)]; [v reflectScrolledClipView:c];
}
static void tileScroll(NSScrollView *self, SEL s) {
    static int deep; if (deep > 6) return;  // a scroller and the list next to it can make each other come and go forever
    deep++; old_tileScroll(self, s); deep--; inset(self);
}
static void (*old_wheel)(NSScrollView *, SEL, NSEvent *);
static void wheel(NSScrollView *self, SEL s, NSEvent *e) { objc_setAssociatedObject(self, &kScrolled, @YES, OBJC_ASSOCIATION_RETAIN); old_wheel(self, s, e); }
static void (*old_setDocument)(NSScrollView *, SEL, NSView *);
static void setDocument(NSScrollView *self, SEL s, NSView *v) { old_setDocument(self, s, v); inset(self); }
static void insetAll(NSView *v) { if ([v isKindOfClass:[NSScrollView class]]) inset((id)v); for (NSView *c in v.subviews) insetAll(c); }
// For the look: what covers the content has changed.
void SOWSafeAreaChanged(NSWindow *w) { insetAll(w.contentView); }

__attribute__((constructor)) static void install(void) {
    REPLACE("NSView", "_safeAreaInsetsFromSuperview", inherited);
    REPLACE("NSScrollView", "tile", tileScroll);
    REPLACE("NSScrollView", "scrollWheel:", wheel);
    REPLACE("NSScrollView", "setDocumentView:", setDocument);
    REPLACE("NSWindow", "layoutIfNeeded", layoutWindow);
}
