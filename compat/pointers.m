// Pointers that WebKit names by a number of macOS' (help, progress, cell, move, the edges of windows, zoom), and "not
// allowed": Darling showed an arrow for all of them. The shapes from 22 on are Cider's own (make_cursor in
// native/src/window.cpp); macOS' numbers are in WebKit's HIServicesSPI.h.
#import "sow.h"
#include <dlfcn.h>

enum { Help = 22, Progress, NotAllowed };

static id (*make)(int);
static Ivar shapeOf;

static int shape(NSCursor *c) {
    if (c == NSCursor.operationNotAllowedCursor) return NotAllowed;
    if (![c respondsToSelector:sel_registerName("_coreCursorType")]) return -1;
    switch (((NSInteger (*)(id, SEL))[c methodForSelector:sel_registerName("_coreCursorType")])(
        c, sel_registerName("_coreCursorType"))) {
    case 3: return NotAllowed;
    case 4: return Progress;
    case 40: return Help;
    case 41: return 3;
    case 42: return 7;
    case 43: return 8;
    case 39: return 4;
    case 27:
    case 28:
    case 38: return 13;
    case 31:
    case 32:
    case 36: return 14;
    case 29:
    case 30:
    case 37: return 20;
    case 33:
    case 34:
    case 35: return 19;
    default: return -1;
    }
}

static id instead(NSCursor *c) {
    static id made[NotAllowed + 1];
    int s = shape(c);
    if (s < 0) return nil;
    if (!made[s] && (made[s] = make(0))) *(int *)((char *)made[s] + ivar_getOffset(shapeOf)) = s;
    return made[s];
}

static id wanted;
static void (*old_set)(id, SEL), (*old_push)(id, SEL), (*old_show)(id, SEL, id);

// In place of the arrow, not after it: that would flicker
static void show(id self, SEL s, id cursor) { old_show(self, s, wanted ?: cursor); }

static void set(NSCursor *self, SEL s) {
    id was = wanted;
    wanted = instead(self);
    old_set(self, s);
    wanted = was;
}

static void push(NSCursor *self, SEL s) {
    id was = wanted;
    wanted = instead(self);
    old_push(self, s);
    wanted = was;
}

__attribute__((constructor)) static void start(void) {
    *(void **)&make = dlsym(RTLD_DEFAULT, "CGSCursorCreateWithShape");
    shapeOf = class_getInstanceVariable(objc_getClass("CGSCursor"), "_shape");
    Method d = class_getInstanceMethod(objc_getClass("NSDisplay"), sel_registerName("setCursor:"));
    if (!make || !shapeOf || !d) return;
    old_show = (void *)method_setImplementation(d, (IMP)show);
    Class c = NSCursor.class;
    old_set = (void *)method_setImplementation(class_getInstanceMethod(c, @selector(set)), (IMP)set);
    old_push = (void *)method_setImplementation(class_getInstanceMethod(c, @selector(push)), (IMP)push);
}
