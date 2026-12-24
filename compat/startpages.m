// Each open tab with the start page has one of its own, and all of them follow what changes: a tab that closes
// becomes a "recently closed" one in every other tab, and each new tab has the background of all looked up again.
// With twenty tabs nearly all of that work was for pages nobody sees, and closing them one by one took longer the
// more there were. A start page that is in no window does it once, when it comes into one.
#import "sow.h"
#import <objc/message.h>

@interface NSObject (SOWStartPages)
- (NSView *)view;
- (BOOL)isViewLoaded;
@end

enum { Rebuild = 1, Look = 2 };

static char dueKey;
static void (*old_rebuild)(id, SEL, BOOL), (*old_look)(id, SEL), (*old_appear)(id, SEL);
static Class pages;

static int due(id c) { return [objc_getAssociatedObject(c, &dueKey) intValue]; }

static void owe(id c, int what) { objc_setAssociatedObject(c, &dueKey, what ? @(what) : nil, OBJC_ASSOCIATION_RETAIN); }

// A new one is built before it is in a window
static BOOL away(id c) {
    static char seen;
    if (![c isViewLoaded]) return NO;
    if (((NSView *)[c view]).window) {
        if (!objc_getAssociatedObject(c, &seen)) objc_setAssociatedObject(c, &seen, @YES, OBJC_ASSOCIATION_RETAIN);
        return NO;
    }
    return objc_getAssociatedObject(c, &seen) != nil;
}

static void rebuild(id self, SEL s, BOOL moving) {
    if (away(self))
        owe(self, due(self) | Rebuild);
    else
        old_rebuild(self, s, moving);
}

static void look(id self, SEL s) {
    if (away(self))
        owe(self, due(self) | Look);
    else
        old_look(self, s);
}

static void appear(id self, SEL s) {
    int d = due(self);
    if (d) {
        owe(self, 0);
        if (d & Rebuild)
            old_rebuild(self, sel_registerName("_rebuildAndApplyDiffableSnapshotAnimatingDifferences:"), NO);
        if (d & Look) old_look(self, sel_registerName("_didUpdateBackgroundAppearance"));
    }
    if (old_appear) {
        old_appear(self, s);
    } else {
        struct objc_super up = {self, class_getSuperclass(pages)};
        ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&up, s);
    }
}

static Method mine(Class c, SEL s) {
    unsigned n;
    Method *all = class_copyMethodList(c, &n), found = NULL;
    for (unsigned i = 0; i < n; i++)
        if (method_getName(all[i]) == s) found = all[i];
    free(all);
    return found;
}

__attribute__((constructor)) static void start(void) {
    pages = objc_getClass("StartPageCollectionViewController");
    if (!pages) return;
    SEL a = @selector(viewWillAppear), r = sel_registerName("_rebuildAndApplyDiffableSnapshotAnimatingDifferences:"),
        l = sel_registerName("_didUpdateBackgroundAppearance");
    Method m = mine(pages, r), n = mine(pages, l), o = mine(pages, a);
    if (!m || !n) return;
    if (o)
        old_appear = (void *)method_setImplementation(o, (IMP)appear);
    else
        class_addMethod(pages, a, (IMP)appear, "v@:");
    old_rebuild = (void *)method_setImplementation(m, (IMP)rebuild);
    old_look = (void *)method_setImplementation(n, (IMP)look);
}
