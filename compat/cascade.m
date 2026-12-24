// A new window opens a little lower and further right than the one that is there, as on a Mac. Safari leaves that to
// AppKit's stored frames, which Darling's put exactly on top of each other: nothing seemed to have happened.
#import "sow.h"
#define STEP 24

static BOOL taken(NSWindow *self, NSRect f) {
    for (NSWindow *w in NSApp.windows) {
        if (w != self && w.visible && !w.miniaturized && w.level == NSNormalWindowLevel &&
            w.styleMask & NSWindowStyleMaskResizable && fabs(NSMinX(w.frame) - NSMinX(f)) < STEP / 2 &&
            fabs(NSMaxY(w.frame) - NSMaxY(f)) < STEP / 2)
            return YES;
    }
    return NO;
}

static char placed;

static void place(NSWindow *w) {
    if (w.visible || objc_getAssociatedObject(w, &placed)) return;
    objc_setAssociatedObject(w, &placed, @YES, OBJC_ASSOCIATION_RETAIN);
    // As large as the screen
    NSRect f = w.frame, all = (w.screen ?: NSScreen.mainScreen).visibleFrame;
    if (NSWidth(f) > NSWidth(all) - 2 * STEP || NSHeight(f) > NSHeight(all) - 2 * STEP) return;
    for (int i = 0; i < 40 && taken(w, f); i++) {
        f.origin.x += STEP;
        f.origin.y -= STEP;
        if (NSMaxX(f) > NSMaxX(all)) f.origin.x = NSMinX(all) + STEP;
        if (NSMinY(f) < NSMinY(all)) f.origin.y = NSMaxY(all) - NSHeight(f) - 8;
    }
    if (!NSEqualRects(f, w.frame)) [w setFrameOrigin:f.origin];
}

static void (*old_order)(NSWindow *, SEL, NSWindowOrderingMode, NSInteger), (*old_key)(NSWindow *, SEL, id);

static void order(NSWindow *self, SEL s, NSWindowOrderingMode how, NSInteger other) {
    if (how != NSWindowOut) place(self);
    old_order(self, s, how, other);
}

static void makeKey(NSWindow *self, SEL s, id sender) {
    place(self);
    old_key(self, s, sender);
}

static IMP put(Class c, SEL s, IMP new) {
    IMP old = class_getMethodImplementation(c, s);
    class_replaceMethod(c, s, new, method_getTypeEncoding(class_getInstanceMethod(c, s)));
    return old;
}

__attribute__((constructor)) static void install(void) {
    Class c = getenv("SOW_SERVICE") ? Nil : objc_getClass("BrowserWindow");
    if (!c) return;
    old_order = (void *)put(c, @selector(orderWindow:relativeTo:), (IMP)order);
    old_key = (void *)put(c, @selector(makeKeyAndOrderFront:), (IMP)makeKey);
}
