// When a layer tree is drawn. Darling starts a timer of 1/60 second at each request and stops it once nothing more is
// asked for. A film with 60 pictures a second then waits a whole picture's time for each, first in WebKit's GPU
// process, then in Safari's window, and on a screen with 144 refreshes a second pictures stay for two refreshes or
// three, as it happens: everything that moves trembles. In the GPU process the first request draws at once. In
// Safari's window pictures keep to the screen's refreshes: every second one at 144 (each one at 60 or 75), a film's
// at the next one. Movements are drawn for the moment when the picture will be seen, and the picture waits for that
// moment (native/src/gl.cpp), however long the drawing took.
#import "sow.h"
#import <objc/runtime.h>
#include <QuartzCore/QuartzCore.h>
#include <pthread.h>
#include "../native/src/window.h"

@interface CALayer (SOWContext)
- (id)_context;
- (void)_startContextTimer;
@end

// The first members of Darling's
struct elf_calls {
    void *(*dlopen)(const char *);
    int (*dlclose)(void *);
    void *(*dlsym)(void *, const char *);
};
extern const struct elf_calls *_elfcalls __attribute__((weak_import));
static int64_t (*window_call)(uint32_t, struct win_call *);

__thread double SOWPictureTime; // when the picture that is being drawn will be seen, 0: now

// A refresh, its number; a picture for each of so many, shown so many later, and `more` as long as the card is slow
static struct {
    double at, period, asked;
    int64_t number;
    int each, ahead, more;
} screen;

static BOOL look(void) {
    double now = CACurrentMediaTime(), v[2];
    if (now - screen.asked < 1) return screen.period > 0;
    screen.asked = now;
    struct win_call c = {.p = v};
    if (!window_call || !window_call(WIN_CLOCK, &c) || v[1] < 0.002 || v[1] > 0.05) {
        screen.period = 0;
        return NO;
    }
    if (screen.period) screen.number += llround((v[0] - screen.at) / v[1]);
    screen.at = v[0];
    screen.period = v[1];
    // 6.5 ms are for drawing
    screen.each = MAX(1, (int)(1 / v[1] / 60 + 0.05));
    screen.ahead = (int)ceil(0.0065 / v[1] + 0.5);
    return YES;
}

// The first one from then on whose number is a multiple
static double refresh(double t, int each) {
    int64_t n = screen.number + (int64_t)ceil((t - screen.at) / screen.period - 1e-3);
    n += ((-n) % each + each) % each;
    return screen.at + (n - screen.number) * screen.period;
}

// For films (media/videorenderer.m): the refresh nearest to a time, and the time between them, 0: unknown. On any thread.
double SOWNearestRefresh(double t, double *period) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
    *period = look() ? screen.period : 0;
    if (*period) t = screen.at + round((t - screen.at) / *period) * *period;
    pthread_mutex_unlock(&lock);
    return t;
}

// The main thread draws the window then
double SOWNextPicture(double after) { return look() ? refresh(after, screen.each) : after + 1 / 60.; }

// Were the last pictures there in time? A large window and a busy card can take longer than 6.5 ms: then a little
// later, but evenly.
static void judge(int64_t ready) {
    static int all, missed, calm;
    static double worst;
    if (!ready) return;
    double late = ready / 1e9 - 1;
    all++;
    worst = MAX(worst, late);
    if (late > 0.35 * screen.period && late < 2.35 * screen.period) missed++;
    if (all < 36) return;
    if (missed > 2 && screen.more < 2) {
        screen.more++;
        calm = 0;
    } else if (screen.more && worst < -0.8 * screen.period) {
        if (++calm > 7) {
            screen.more--;
            calm = 0;
        }
    } else {
        calm = 0;
    }
    all = missed = 0;
    worst = -1;
}

extern BOOL SOWUnseenChange(CALayer *), SOWNothingMoves(id); // unseen.m
static NSHashTable *contexts;
static char lastKey, nextKey;
static Ivar timerPlace, requestPlace;
static BOOL service, film;
static void (*old_start)(id, SEL), (*old_fire)(id, SEL, id), (*old_film)(id, SEL),
    (*old_begin)(id, SEL, double, void *);

static double number(id self, void *key) { return [objc_getAssociatedObject(self, key) doubleValue]; }

static void keep(id self, void *key, double v) { objc_setAssociatedObject(self, key, @(v), OBJC_ASSOCIATION_RETAIN); }

static void at(id self, NSTimer *t, double when, double now) {
    keep(self, &nextKey, when);
    [t setFireDate:[NSDate dateWithTimeIntervalSinceNow:MAX(0, when - now)]];
}

// Nothing moves, and somebody presses a key or the mouse: that picture needs no even distance to the one before it.
// It is drawn as soon as the views are ready and shown at the next refresh, not up to two refreshes later. What moves
// from then on keeps to the refreshes again.
extern double SOWLastInput;

static BOOL alone(double now, double last) { return now - last > 0.05 && now - SOWLastInput < 0.2; }

static void start(id self, SEL s) {
    if (![NSThread isMainThread]) {
        old_start(self, s);
        return;
    }
    NSTimer *had = object_getIvar(self, timerPlace);
    old_start(self, s);
    NSTimer *t = object_getIvar(self, timerPlace);
    double now = CACurrentMediaTime(), last = number(self, &lastKey);
    if (service || !look()) {
        if (!had) [t setFireDate:[NSDate dateWithTimeIntervalSinceNow:MAX(0, MIN(last + 0.005 - now, 0.005))]];
        return;
    }
    if (!contexts) contexts = [[NSHashTable weakObjectsHashTable] retain];
    if (!had) [contexts addObject:self];
    if (!film && alone(now, last)) {
        if (!had) at(self, t, now, now);
        return;
    }
    double when = refresh(MAX(now, last + screen.period / 2), film ? 1 : screen.each);
    if (!had || (film && when < number(self, &nextKey) - 1e-4)) at(self, t, when, now);
}

double SOWHoldPictures; // until then the window keeps the picture it has

static void fire(id self, SEL s, id timer) {
    double now = CACurrentMediaTime();
    if (now < SOWHoldPictures) {
        [object_getIvar(self, timerPlace) setFireDate:[NSDate dateWithTimeIntervalSinceNow:0.004]];
        return;
    }
    if (service || !look()) {
        keep(self, &lastKey, now);
        old_fire(self, s, timer);
        return;
    }
    // It moves where nobody sees it
    if (requestPlace && !*((BOOL *)self + ivar_getOffset(requestPlace)) && now - number(self, &lastKey) < 1 &&
        SOWNothingMoves(self)) {
        at(self, timer, refresh(now + screen.period / 2, screen.each), now);
        return;
    }
    double when = number(self, &nextKey);
    if (alone(now, number(self, &lastKey))) {
        keep(self, &lastKey, now);
        struct win_call c = {};
        window_call(WIN_DUE, &c);
        SOWPictureTime = now + screen.period;
        old_fire(self, s, timer);
        SOWPictureTime = 0;
        NSTimer *t = object_getIvar(self, timerPlace);
        if (t) at(self, t, refresh(now + screen.period * screen.each / 2, screen.each), CACurrentMediaTime());
        return;
    }
    // Hardly late: still the picture that was meant
    if (now < when || now - when > screen.period * screen.each)
        when = refresh(now - screen.period * (screen.each - 1e-3), screen.each);
    keep(self, &lastKey, when);
    // Half a refresh before, as Windows takes what is there then
    double seen = when + (screen.ahead + screen.more) * screen.period;
    struct win_call c = {.rect = {seen - screen.period / 2}};
    judge(window_call(WIN_DUE, &c));
    SOWPictureTime = seen;
    old_fire(self, s, timer);
    SOWPictureTime = 0;
    c.rect.x = 0;
    window_call(WIN_DUE, &c);
    NSTimer *t = object_getIvar(self, timerPlace);
    if (t) {
        now = CACurrentMediaTime();
        at(self, t, refresh(MAX(when + screen.period / 2, now - screen.period / 2), screen.each), now);
    }
}

// On the main thread
static void filmed(id self, SEL s) {
    if (SOWUnseenChange(self)) return;
    film = YES;
    old_film(self, s);
    film = NO;
}

static void beginFrame(id self, SEL s, double t, void *stamp) { old_begin(self, s, SOWPictureTime ?: t, stamp); }

// While the main thread has a queue of work (ten new tabs) the timer above never has its turn, and the window stands
// still until all is done. And every step of that work was followed by laying out and drawing the whole window, which
// the next step changed again. So windows are brought up to date again only after as long as the last time took (at
// once after a key or click), and what they drew is shown right then if it is late.
static void (*old_all)(id, SEL);

@interface SOWLateDisplay : NSObject
@end

// When a window whose edge is pulled was last drawn
static double ended, took;
static BOOL later;
double SOWPulled;

static void all(id self, SEL s) {
    double now = CACurrentMediaTime(), wait = SOWLastInput > ended ? 0 : MIN(took, 0.06) - (now - ended);
    if (took > 0.005 && wait > 0) {
        if (!later) {
            later = YES;
            [SOWLateDisplay
                performSelector:@selector(display)
                     withObject:nil
                     afterDelay:wait
                        inModes:@[ NSRunLoopCommonModes, NSModalPanelRunLoopMode, NSEventTrackingRunLoopMode ]];
        }
        return;
    }
    // Safari changes its tab bar in the commit, for which Darling uses such a timer as well
    [objc_getClass("CATransaction") flush];
    // The window has just been drawn at its new size, and the next one is on its way
    if (now < SOWPulled + 0.06) {
        if (!later) {
            later = YES;
            [SOWLateDisplay
                performSelector:@selector(display)
                     withObject:nil
                     afterDelay:0.06
                        inModes:@[ NSRunLoopCommonModes, NSModalPanelRunLoopMode, NSEventTrackingRunLoopMode ]];
        }
        return;
    }
    old_all(self, s);
    ended = CACurrentMediaTime();
    took = ended - now;
    if (took < 0.005) return;
    for (id c in contexts.allObjects) {
        NSTimer *t = object_getIvar(c, timerPlace);
        if (t && ended - number(c, &nextKey) > 0.02) [t fire];
    }
}

@implementation SOWLateDisplay

+ (void)display {
    later = NO;
    took = 0;
    all(NSApp, @selector(_displayAllWindowsIfNeeded));
}

@end

// WebKit scrolls on a thread of its own: it moves dozens of layers 144 times a second. Darling posted a task to the
// main thread for each change of each layer, and a run loop does one such task in a round. WebKit's own messages
// waited behind hundreds of them, and a page got no new picture for up to 3 s while the wheel turned. Now one task
// takes all that has changed.
static void (*old_changed)(id, SEL);
static pthread_mutex_t changedLock = PTHREAD_MUTEX_INITIALIZER;
static CFMutableSetRef changedLayers;

@interface SOWChanged : NSObject
@end

@implementation SOWChanged

+ (void)all {
    pthread_mutex_lock(&changedLock);
    CFSetRef all = changedLayers;
    changedLayers = NULL;
    pthread_mutex_unlock(&changedLock);
    if (!all) return;
    for (CALayer *l in (NSSet *)all)
        old_changed(l, @selector(_startContextTimer));
    CFRelease(all);
}

@end

static void changed(CALayer *self, SEL s) {
    // Only whether there is one: it belongs to the main thread
    if (pthread_main_np()) {
        if (film || !SOWUnseenChange(self)) old_changed(self, s);
        return;
    }
    if (![self _context]) return;
    pthread_mutex_lock(&changedLock);
    BOOL first = !changedLayers;
    if (first) {
        CFSetCallBacks same = kCFTypeSetCallBacks;
        same.equal = NULL;
        same.hash = NULL;
        changedLayers = CFSetCreateMutable(NULL, 0, &same);
    }
    CFSetAddValue(changedLayers, self);
    pthread_mutex_unlock(&changedLock);
    if (first) {
        [SOWChanged
            performSelectorOnMainThread:@selector(all)
                             withObject:nil
                          waitUntilDone:NO
                                  modes:@[ NSDefaultRunLoopMode, NSRunLoopCommonModes, NSModalPanelRunLoopMode ]];
    }
}

__attribute__((constructor)) static void begin(void) {
    Method m = class_getInstanceMethod([CALayer class], @selector(_startContextTimer));
    if (m && [CALayer instancesRespondToSelector:@selector(_context)])
        old_changed = (void *)method_setImplementation(m, (IMP)changed);
    Class c = objc_getClass("CALayerContext");
    Method a = class_getInstanceMethod(c, sel_getUid("startTimerIfNeeded")),
           b = class_getInstanceMethod(c, sel_getUid("timer:"));
    if (!a || !b || !(timerPlace = class_getInstanceVariable(c, "_timer"))) return;
    requestPlace = class_getInstanceVariable(c, "_renderRequested");
    void *lib = &_elfcalls && _elfcalls ? _elfcalls->dlopen("cider-window") : NULL;
    if (lib) window_call = _elfcalls->dlsym(lib, "window_call");
    service = getenv("SOW_SERVICE") != NULL;
    old_start = (void *)method_setImplementation(a, (IMP)start);
    old_fire = (void *)method_setImplementation(b, (IMP)fire);
    Method f = class_getInstanceMethod(objc_getClass("CALayerHost"), sel_getUid("_frameDidChange")),
           r = class_getInstanceMethod(objc_getClass("CARenderer"), sel_getUid("beginFrameAtTime:timeStamp:"));
    if (!service && !getenv("SOW_NOQUEUE")) {
        old_all = (void *)method_setImplementation(
            class_getInstanceMethod(objc_getClass("NSApplication"), sel_getUid("_displayAllWindowsIfNeeded")),
            (IMP)all);
    }
    if (f) old_film = (void *)method_setImplementation(f, (IMP)filmed);
    if (r) old_begin = (void *)method_setImplementation(r, (IMP)beginFrame);
}
