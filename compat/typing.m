// Typing in the address field: the letter comes first, the list under it a moment later.
#import "sow.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <QuartzCore/CABase.h>
#define TIME(what)                                                               \
    do {                                                                         \
        static int on = -1;                                                      \
        if (on < 0) on = getenv("SOW_TIMES") != NULL;                            \
        if (on) fprintf(stderr, "[time] %.3f %s\n", CACurrentMediaTime(), what); \
    } while (0)

// The second one: also clicks (frames.m)
static double lastKey;
double SOWLastInput;
extern double SOWPulled;

static void (*old_sendEvent)(NSApplication *, SEL, NSEvent *);

static void sendEvent(NSApplication *self, SEL s, NSEvent *e) {
    if (e.type == NSKeyDown) {
        lastKey = CACurrentMediaTime();
        TIME("key");
    }
    if (e.type == NSKeyDown || e.type == NSLeftMouseDown || e.type == NSLeftMouseUp || e.type == NSRightMouseDown)
        SOWLastInput = CACurrentMediaTime();
    BOOL k = e.type == NSKeyDown;
    if (k) TIME("key");
    old_sendEvent(self, s, e);
    if (k) TIME("key done");
}

static void (*old_flush)(id, SEL);

static void flush(id self, SEL s) {
    TIME("flush");
    old_flush(self, s);
    TIME("flushed");
}

static double quiet(void) { return CACurrentMediaTime() - lastKey; }

@interface SOWLater : NSObject
@end
static NSHashTable *lists;

@implementation SOWLater

+ (void)lists {
    for (NSWindow *w in lists.allObjects)
        if (w.visible && w.viewsNeedDisplay) [w displayIfNeeded];
}

@end

static void (*old_display)(NSWindow *, SEL);

static void display(NSWindow *self, SEL s) {
    static Class list;
    if (!list) list = objc_getClass("CompletionListWindow");
    if (list && [self isKindOfClass:list] && self.visible && self.viewsNeedDisplay && quiet() < 0.05) {
        if (!lists) lists = [[NSHashTable weakObjectsHashTable] retain];
        [lists addObject:self];
        [NSObject cancelPreviousPerformRequestsWithTarget:[SOWLater class] selector:@selector(lists) object:nil];
        [SOWLater performSelector:@selector(lists) withObject:nil afterDelay:0.05];
        return;
    }
    BOOL d = self.viewsNeedDisplay;
    if (d) TIME(object_getClassName(self));
    old_display(self, s);
    if (d) TIME("displayed");
    if (d && self.inLiveResize) SOWPulled = CACurrentMediaTime();
}

__attribute__((constructor)) static void SOWInstallTyping(void) {
    if (getenv("SOW_SERVICE")) return;
    REPLACE("NSApplication", "sendEvent:", sendEvent);
    REPLACE("CALayerContext", "flush", flush);
    REPLACE("NSWindow", "_layoutAndDisplayIfNeeded", display);
}
