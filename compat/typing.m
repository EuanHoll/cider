// Typing in the address field: the letter comes first, the list under it a moment later, the small pictures in the list last.
// (Each picture is a SwiftUI view that takes 5 to 10 ms, and Safari lays all of them out again after every letter.)
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <QuartzCore/CABase.h>
#include <dlfcn.h>
#include <pthread.h>
#define REPLACE(c, s, f) do { Method m = class_getInstanceMethod(objc_getClass(c), sel_registerName(s)); if (m) old_##f = (void *)method_setImplementation(m, (IMP)f); } while (0)

#define TIME(what) do { static int on = -1; if (on < 0) on = getenv("SOW_TIMES") != NULL; if (on) fprintf(stderr, "[time] %.3f %s\n", CACurrentMediaTime(), what); } while (0)
#define PAUSE 0.5 // seconds without a key; the slow work starts then
static double lastKey; double SOWLastInput;       // the second one: also clicks (frames.m)
static void (*old_sendEvent)(NSApplication *, SEL, NSEvent *);
static void sendEvent(NSApplication *self, SEL s, NSEvent *e) { if (e.type == NSKeyDown) lastKey = CACurrentMediaTime(); if (e.type == NSKeyDown || e.type == NSLeftMouseDown || e.type == NSLeftMouseUp || e.type == NSRightMouseDown) SOWLastInput = CACurrentMediaTime(); BOOL k = e.type == NSKeyDown; if (k) TIME("key"); old_sendEvent(self, s, e); if (k) TIME("key done"); }
static void (*old_flush)(id, SEL); static void flush(id self, SEL s) { TIME("flush"); old_flush(self, s); TIME("flushed"); }
static double quiet(void) { return CACurrentMediaTime() - lastKey; }

@interface SOWLater : NSObject @end
static NSHashTable *icons, *lists; static BOOL now;
@implementation SOWLater
+ (void)icons {
    if (quiet() < PAUSE) { [self performSelector:_cmd withObject:nil afterDelay:0.1]; return; }
    double start = CACurrentMediaTime();
    for (NSView *v in icons.allObjects) {
        if (CACurrentMediaTime() - start > 0.015) break;
        [icons removeObject:v]; if (!v.window) continue;
        now = YES; [v setNeedsLayout:YES]; [v layout]; now = NO; [v setNeedsDisplay:YES];
    }
    if (icons.count) [self performSelector:_cmd withObject:nil afterDelay:0.01];
}
+ (void)lists { for (NSWindow *w in lists.allObjects) if (w.visible && w.viewsNeedDisplay) [w displayIfNeeded]; }
@end

static void (*old_iconLayout)(NSView *, SEL);
static void iconLayout(NSView *self, SEL s) {
    if (now) { old_iconLayout(self, s); return; }
    if (!icons) icons = [[NSHashTable weakObjectsHashTable] retain];
    if (!icons.count) [SOWLater performSelector:@selector(icons) withObject:nil afterDelay:MAX(PAUSE - quiet(), 0)];
    [icons addObject:self];
}
static void hookIcons(void) { // a Swift class that exists from its first use on
    Class c = objc_getClass("_TtGC7SwiftUI13NSHostingViewV14SafariSharedUI25WBSCompletionListIconView_"); if (!c || old_iconLayout) return;
    Method m = class_getInstanceMethod(c, @selector(layout)); old_iconLayout = (void *)method_getImplementation(m); class_replaceMethod(c, @selector(layout), (IMP)iconLayout, "v@:");
}
// SwiftUI brings its views up to date whenever the main loop is about to wait. A letter changes every picture in the list,
// which takes 0.1 to 0.2 s, so that waits for a pause in the typing as well.
static CFRunLoopObserverCallBack updateSwiftUI;
static void SOWUpdateSwiftUI(CFRunLoopObserverRef o, CFRunLoopActivity a, void *info) {
    static BOOL later; double left = PAUSE - quiet();
    if (left <= 0) { updateSwiftUI(o, a, info); return; }
    if (later) return; later = YES;
    CFRunLoopTimerRef t = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent() + left, 0, 0, 0, ^(CFRunLoopTimerRef x) { later = NO; }); // its firing makes the loop come by here again
    CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes); CFRelease(t);
}
static CFRunLoopObserverRef SOWObserverCreate(CFAllocatorRef m, CFOptionFlags a, Boolean repeats, CFIndex order, CFRunLoopObserverCallBack f, CFRunLoopObserverContext *c) {
    Dl_info i; static const void *other; const void *from = __builtin_return_address(0);    // other: it was not SwiftUI; pages make these all the time, and looking up a caller is slow
    if (!updateSwiftUI && from != other && a == (kCFRunLoopBeforeWaiting | kCFRunLoopExit) && pthread_main_np() && dladdr(from, &i)) { if (strstr(i.dli_fname, "/SwiftUI")) { updateSwiftUI = f; f = SOWUpdateSwiftUI; } else other = from; }
    return CFRunLoopObserverCreate(m, a, repeats, order, f, c);
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *a, *b; } SOWObserver = {(const void *)SOWObserverCreate, (const void *)CFRunLoopObserverCreate};

static void (*old_display)(NSWindow *, SEL);
static void display(NSWindow *self, SEL s) {
    static Class list; if (!list) list = objc_getClass("CompletionListWindow");
    if (list && [self isKindOfClass:list] && self.visible && self.viewsNeedDisplay && quiet() < 0.05) {
        if (!lists) lists = [[NSHashTable weakObjectsHashTable] retain];
        [lists addObject:self]; [NSObject cancelPreviousPerformRequestsWithTarget:[SOWLater class] selector:@selector(lists) object:nil]; [SOWLater performSelector:@selector(lists) withObject:nil afterDelay:0.05]; return;
    }
    if (list && !old_iconLayout && [self isKindOfClass:list]) hookIcons();
    BOOL d = self.viewsNeedDisplay; if (d) TIME(object_getClassName(self)); old_display(self, s); if (d) TIME("displayed");
}
__attribute__((constructor)) static void SOWInstallTyping(void) {
    if (getenv("SOW_SERVICE")) return;
    REPLACE("NSApplication", "sendEvent:", sendEvent); REPLACE("CALayerContext", "flush", flush); REPLACE("NSWindow", "_layoutAndDisplayIfNeeded", display);
}
