// A notch of the mouse wheel moves a page by 120 points. In one jump, as WebKit does it for a mouse without a Mac's fine steps, the eye loses its place.
// As Windows' browsers do, it is spread over a fifth of a second here, a step for each picture. Notches that follow each other add up. Lists of
// Safari's own move softly by Darling (NSScrollView).
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
@interface NSEvent (SOWMouse) - (id)initWithType:(NSEventType)t location:(NSPoint)p modifierFlags:(NSUInteger)m window:(NSWindow *)w deltaY:(CGFloat)y; - (void)_setPreciseScrollingDeltaX:(CGFloat)x deltaY:(CGFloat)y phase:(NSEventPhase)p; @end
extern double SOWNextPicture(double after);             // frames.m
#define LONG 0.22
#define LINE 40                                         // WebKit's, in points
static struct { double at; CGPoint by; } notch[16]; static int count; static CGPoint done; static id page; static NSPoint place; static NSUInteger keys; static NSTimer *timer;     // main thread only
static void (*old_wheel)(id, SEL, NSEvent *);
static void stop(void) { count = 0; done = CGPointZero; [timer invalidate]; [timer release]; timer = nil; [page release]; page = nil; }
static void step(double now) {
    CGPoint all = CGPointZero; int left = 0;
    for (int i = 0; i < count; i++) { double u = MAX(0, MIN(1, (now - notch[i].at) / LONG)), s = u * u * (6 - 8 * u + 3 * u * u); all.x += notch[i].by.x * s; all.y += notch[i].by.y * s; left += u < 1; }       // quick to begin, slow to end
    double x = round(all.x) - done.x, y = round(all.y) - done.y; done.x += x; done.y += y; NSWindow *w = [page window];
    if (w && (x || y)) { NSEvent *e = [[NSClassFromString(@"NSEvent_mouse") alloc] initWithType:NSEventTypeScrollWheel location:place modifierFlags:keys window:w deltaY:0]; [e _setPreciseScrollingDeltaX:x deltaY:y phase:NSEventPhaseNone]; id p = [page retain]; old_wheel(p, @selector(scrollWheel:), e); [p release]; [e release]; }
    if (!left || !w) stop();
}
@interface SOWWheel : NSObject @end
@implementation SOWWheel + (void)turn:(NSTimer *)t { double now = CACurrentMediaTime(), next = SOWNextPicture(now); step(next); if (timer) [timer setFireDate:[NSDate dateWithTimeIntervalSinceNow:next + 0.002 - now]]; } @end
static void wheel(id self, SEL s, NSEvent *e) {
    CGPoint by = { e.scrollingDeltaX * LINE, e.scrollingDeltaY * LINE };
    if (e.hasPreciseScrollingDeltas || e.phase || e.momentumPhase || (!by.x && !by.y) || e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) { if (timer) stop(); old_wheel(self, s, e); return; }
    if (timer && (page != self || by.x * (count ? notch[count - 1].by.x : 0) < 0 || by.y * (count ? notch[count - 1].by.y : 0) < 0)) stop();          // another page, or back again
    double now = CACurrentMediaTime(); while (count && (count == 16 || now - notch[0].at > LONG)) { done.x -= notch[0].by.x; done.y -= notch[0].by.y; memmove(notch, notch + 1, --count * sizeof *notch); }
    notch[count].at = now; notch[count++].by = by; place = e.locationInWindow; keys = e.modifierFlags; if (timer) return;
    page = [self retain]; timer = [[NSTimer timerWithTimeInterval:1 / 60. target:[SOWWheel class] selector:@selector(turn:) userInfo:nil repeats:YES] retain]; [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes]; [SOWWheel turn:timer];
}
__attribute__((constructor)) static void start(void) {
    if (getenv("SOW_SERVICE") || ![NSClassFromString(@"NSEvent_mouse") instancesRespondToSelector:@selector(_setPreciseScrollingDeltaX:deltaY:phase:)]) return;
    Method m = class_getInstanceMethod(NSClassFromString(@"WKWebView"), @selector(scrollWheel:)); if (m) old_wheel = (void *)method_setImplementation(m, (IMP)wheel);
}
