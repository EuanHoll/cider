// Input goes before pictures. The run loop lays out and draws the windows before it takes the next event, so ten tabs
// closed quickly cost ten pictures of the whole window, nine of which nobody would see. While a key or a click is
// waiting there is a picture only every tenth of a second, and if pictures take long, only so many that two thirds of
// the time are left for the input.
#import "sow.h"
#include <QuartzCore/CABase.h>
#include <dlfcn.h>
typedef struct OpaqueEventRef *Event;
static void *(*queue)(void);
static Event (*find)(void *, Boolean (*)(Event, void *), void *);
static CGEventRef (*picture)(Event);
static void (*fetch)(void);

static Boolean counts(Event e, void *info) {
    CGEventRef c = picture(e);
    if (!c) return NO;
    int t = CGEventGetType(c);
    CFRelease(c);
    return t == kCGEventKeyDown || t == kCGEventLeftMouseDown || t == kCGEventRightMouseDown;
}

BOOL SOWInputWaiting(void) {
    static BOOL inside;
    if (inside || !queue || !find || !picture || !fetch) return NO;
    inside = YES;
    fetch();
    BOOL more = find(queue(), counts, NULL) != NULL;
    inside = NO;
    return more;
}

// Between two halves of a change that belong together the windows aren't drawn; at most a quarter of a second, should
// the second never come.
static double held;

void SOWHoldWindows(BOOL hold) { held = hold ? CACurrentMediaTime() + 0.25 : 0; }

static void (*old_all)(NSApplication *, SEL);

static void all(NSApplication *self, SEL s) {
    static double last, rest = 0.1;
    double now = CACurrentMediaTime();
    if (now < held) return;
    if (now - last < rest && SOWInputWaiting()) return;
    old_all(self, s);
    last = CACurrentMediaTime();
    rest = MIN(MAX(2 * (last - now), 0.1), 0.5);
}

__attribute__((constructor)) static void start(void) {
    if (getenv("SOW_SERVICE")) return;
    queue = dlsym(RTLD_DEFAULT, "GetMainEventQueue");
    find = dlsym(RTLD_DEFAULT, "FindSpecificEventInQueue");
    picture = dlsym(RTLD_DEFAULT, "CopyEventCGEvent");
    fetch = dlsym(RTLD_DEFAULT, "_CGSProcessNativeConnectionEvents");
    Method m = class_getInstanceMethod([NSApplication class], sel_registerName("_displayAllWindowsIfNeeded"));
    if (m && queue && find && picture && fetch) old_all = (void *)method_setImplementation(m, (IMP)all);
}
