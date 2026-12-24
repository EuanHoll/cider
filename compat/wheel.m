// A notch of the mouse wheel moves a page by 120 points. In one jump, as WebKit does it for a mouse without a Mac's
// fine steps, the eye loses its place. As Windows' browsers do, it is spread over a fifth of a second here, a step
// for each picture. Notches that follow each other add up. Lists of Safari's own move softly by Darling
// (NSScrollView).
// The steps are one gesture, as fingers on a trackpad make it: begun, changed, ended. A page that listens to the
// wheel and could stop it (figma.com, every page with a soft scrolling of its own) is asked at the start of a
// gesture; after that the steps no longer wait for its thread. Without a gesture each step waited, and with a busy
// page there were six pictures a second. Only up and down: a gesture to the side can mean "go back" to Safari.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

@interface NSEvent (SOWMouse)
- (id)initWithType:(NSEventType)t
          location:(NSPoint)p
     modifierFlags:(NSUInteger)m
            window:(NSWindow *)w
            deltaY:(CGFloat)y;
- (void)_setPreciseScrollingDeltaX:(CGFloat)x deltaY:(CGFloat)y phase:(NSEventPhase)p;
@end

@interface WKWebView : NSView
@end

@interface WKWebView (SOWEdges)
- (void)_setRubberBandingEnabled:(NSUInteger)edges;
@end
extern double SOWNextPicture(double after); // frames.m
#define LONG 0.22
#define LINE 40 // WebKit's, in points

// Main thread only
static struct {
    double at;
    CGPoint by;
} notch[16];

static int count;
static CGPoint done;
static id page;
static NSPoint place;
static NSUInteger keys;
static NSTimer *timer;
static void (*old_wheel)(id, SEL, NSEvent *);
static BOOL begun;

static void send(double x, double y, NSEventPhase phase) {
    NSWindow *w = [page window];
    if (!w) return;
    NSEvent *e = [[NSClassFromString(@"NSEvent_mouse") alloc] initWithType:NSEventTypeScrollWheel
                                                                  location:place
                                                             modifierFlags:keys
                                                                    window:w
                                                                    deltaY:0];
    [e _setPreciseScrollingDeltaX:x deltaY:y phase:phase];
    id p = [page retain];
    // A page springs back from its end under fingers, not under a wheel
    if (phase == NSEventPhaseBegan && [p respondsToSelector:@selector(_setRubberBandingEnabled:)])
        [p _setRubberBandingEnabled:0];
    old_wheel(p, @selector(scrollWheel:), e);
    // While a page has not answered an event WebKit keeps the next ones back, until there are ten; only then it moves
    // the page by itself. Those without a movement count as well, are made one with the next that has some, and are
    // never told to the page.
    if (phase == NSEventPhaseChanged) {
        [e _setPreciseScrollingDeltaX:0 deltaY:0 phase:phase];
        for (int i = 0; i < 9; i++)
            old_wheel(p, @selector(scrollWheel:), e);
    }
    [p release];
    [e release];
}

static NSTimer *quiet;

static void hush(void) {
    [quiet invalidate];
    [quiet release];
    quiet = nil;
}

static void stop(void) {
    hush();
    if (begun) {
        begun = NO;
        send(0, 0, NSEventPhaseEnded);
    }
    count = 0;
    done = CGPointZero;
    [timer invalidate];
    [timer release];
    timer = nil;
    [page release];
    page = nil;
}

static void step(double now) {
    CGPoint all = CGPointZero;
    int left = 0;
    // Quick to begin, slow to end
    for (int i = 0; i < count; i++) {
        double u = MAX(0, MIN(1, (now - notch[i].at) / LONG)), s = u * u * (6 - 8 * u + 3 * u * u);
        all.x += notch[i].by.x * s;
        all.y += notch[i].by.y * s;
        left += u < 1;
    }
    double x = round(all.x) - done.x, y = round(all.y) - done.y;
    done.x += x;
    done.y += y;
    NSWindow *w = [page window];
    if (w && (x || y)) {
        BOOL side = x != 0;
        if (side && begun) {
            begun = NO;
            send(0, 0, NSEventPhaseEnded);
        }
        NSEventPhase phase = side || SOWOldWay("wheel") ? NSEventPhaseNone
                             : begun                    ? NSEventPhaseChanged
                                                        : NSEventPhaseBegan;
        begun = phase != NSEventPhaseNone;
        send(x, y, phase);
    }
    if (!left || !w) stop();
}

@interface SOWWheel : NSObject
@end

@implementation SOWWheel

+ (void)over:(NSTimer *)t {
    stop();
}

+ (void)turn:(NSTimer *)t {
    double now = CACurrentMediaTime(), next = SOWNextPicture(now);
    step(next);
    if (timer) [timer setFireDate:[NSDate dateWithTimeIntervalSinceNow:next + 0.002 - now]];
}

@end

// Fine steps from Windows, of a touchpad or a wheel without notches: they move the page as they are, and are over
// when none has come for a moment.
static void fine(id self, NSEvent *e) {
    if (timer || page != self) {
        stop();
        page = [self retain];
    }
    place = e.locationInWindow;
    keys = e.modifierFlags;
    NSEventPhase phase = begun ? NSEventPhaseChanged : NSEventPhaseBegan;
    begun = YES;
    send(0, e.scrollingDeltaY, phase);
    if (quiet) {
        [quiet setFireDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
    } else if (page) {
        quiet = [[NSTimer timerWithTimeInterval:0.15
                                         target:[SOWWheel class]
                                       selector:@selector(over:)
                                       userInfo:nil
                                        repeats:NO] retain];
        [[NSRunLoop mainRunLoop] addTimer:quiet forMode:NSRunLoopCommonModes];
    }
}

static void wheel(id self, SEL s, NSEvent *e) {
    CGPoint by = {e.scrollingDeltaX * LINE, e.scrollingDeltaY * LINE};
    if (e.hasPreciseScrollingDeltas && !e.phase && !e.momentumPhase && by.y && !by.x &&
        !(e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) && !SOWOldWay("wheel"))
        return fine(self, e);
    if (quiet) stop();
    if (e.hasPreciseScrollingDeltas || e.phase || e.momentumPhase || (!by.x && !by.y) ||
        e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) {
        if (timer) stop();
        old_wheel(self, s, e);
        return;
    }
    // Another page, or back again
    if (timer && (page != self || by.x * (count ? notch[count - 1].by.x : 0) < 0 ||
                  by.y * (count ? notch[count - 1].by.y : 0) < 0))
        stop();
    double now = CACurrentMediaTime();
    while (count && (count == 16 || now - notch[0].at > LONG)) {
        done.x -= notch[0].by.x;
        done.y -= notch[0].by.y;
        memmove(notch, notch + 1, --count * sizeof *notch);
    }
    notch[count].at = now;
    notch[count++].by = by;
    place = e.locationInWindow;
    keys = e.modifierFlags;
    if (timer) return;
    page = [self retain];
    timer = [[NSTimer timerWithTimeInterval:1 / 60.
                                     target:[SOWWheel class]
                                   selector:@selector(turn:)
                                   userInfo:nil
                                    repeats:YES] retain];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    [SOWWheel turn:timer];
}

__attribute__((constructor)) static void start(void) {
    if (getenv("SOW_SERVICE") || ![NSClassFromString(@"NSEvent_mouse")
                                     instancesRespondToSelector:@selector(_setPreciseScrollingDeltaX:deltaY:phase:)])
        return;
    Method m = class_getInstanceMethod(NSClassFromString(@"WKWebView"), @selector(scrollWheel:));
    if (m) old_wheel = (void *)method_setImplementation(m, (IMP)wheel);
}
