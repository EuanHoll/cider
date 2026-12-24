// The last picture of a film stays while its page builds the film's layer again. A page that moves its player, as
// YouTube does soon after the start, makes WebKit throw the film's layer away; the new one comes when the page's
// scripts have finished, a second and more later, and until then there was a hole in the page, though the sound went
// on. So Safari puts the last picture there, and asks the page whether a film still plays in it: the page answers
// when its scripts have finished. If not, the film was closed, and the picture goes at once.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#import <IOSurface/IOSurface.h>
#include <pthread.h>

@interface NSObject (SOWPage)
- (void)_evaluateJavaScriptWithoutUserGesture:(NSString *)s completionHandler:(void (^)(id, NSError *))done;
@end
#define FILMS 16
#define DEEP 48

// up: the layers above, with the picture's place in each; the last is a view's
struct film {
    CALayer *host;
    id picture;
    CGRect place;
    double when;
    int depth;

    struct {
        CALayer *layer;
        CGRect all, seen;
        unsigned at;
        const void *below;
    } up[DEEP];
};
static struct film films[FILMS], still; // still: the one that is waited for, one at a time

// level: the layer of still.up the box is in
static struct {
    CALayer *box;
    int level, number;
    double end;
    NSView *page;
    const void *others[FILMS];
} hold;

static void forget(struct film *f) {
    [f->host release];
    [f->picture release];
    for (int i = 0; i < f->depth; i++)
        [f->up[i].layer release];
    memset(f, 0, sizeof *f);
}

static void end(void) {
    if (!hold.box) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [hold.box removeFromSuperlayer];
    [CATransaction commit];
    [hold.box release];
    [hold.page release];
    forget(&still);
    int n = hold.number;
    memset(&hold, 0, sizeof hold);
    hold.number = n;
}

// The lowest of the layers above the film that is still in the page; -1: all are, and the film too. The last one:
// another page is there.
static int left(struct film *f) {
    int k = f->depth - 1;
    while (k > 0 && f->up[k - 1].layer.superlayer == f->up[k].layer)
        k--;
    return !k && f->host.superlayer == f->up[0].layer ? -1 : k;
}

static void put(int to) {
    CGRect all = still.up[to].all, seen = still.up[to].seen;
    CALayer *u = still.up[to].layer;
    NSArray *in = u.sublayers;
    unsigned at = MIN(still.up[to].at, (unsigned)in.count);
    hold.level = to;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    // Over what was below the film
    [hold.box removeFromSuperlayer];
    for (unsigned i = 0; i < in.count; i++)
        if (in[i] == still.up[to].below) at = i + 1;
    hold.box.frame = seen;
    ((CALayer *)hold.box.sublayers[0]).frame = CGRectOffset(all, -seen.origin.x, -seen.origin.y);
    [u insertSublayer:hold.box atIndex:MIN(at, (unsigned)u.sublayers.count)];
    [CATransaction commit];
}

// The film's process draws into its surfaces in turn, so this one is ours.
static id copy(IOSurfaceRef s) {
    size_t w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s), from = IOSurfaceGetBytesPerRow(s);
    const char *p = IOSurfaceGetBaseAddress(s);
    if (!p) return [(id)s retain];
    IOSurfaceRef n = IOSurfaceCreate((CFDictionaryRef) @{
        (id)kIOSurfaceWidth : @(w),
        (id)kIOSurfaceHeight : @(h),
        (id)kIOSurfaceBytesPerElement : @4,
        (id)kIOSurfacePixelFormat : @((unsigned)'BGRA')
    });
    if (!n || IOSurfaceLock(n, 0, NULL)) {
        if (n) CFRelease(n);
        return [(id)s retain];
    }
    char *q = IOSurfaceGetBaseAddress(n);
    size_t to = IOSurfaceGetBytesPerRow(n);
    if (from == to) {
        memcpy(q, p, h * to);
    } else {
        for (size_t y = 0; y < h; y++)
            memcpy(q + y * to, p + y * from, w * 4);
    }
    IOSurfaceUnlock(n, 0, NULL);
    return (id)n;
}

// Before a film's layer goes, its process sends a picture with nothing in it.
static BOOL empty(id picture) {
    if (CFGetTypeID((CFTypeRef)picture) != IOSurfaceGetTypeID() ||
        IOSurfaceGetPixelFormat((IOSurfaceRef)picture) != 'BGRA')
        return NO;
    IOSurfaceRef s = (IOSurfaceRef)picture;
    const uint8_t *p = IOSurfaceGetBaseAddress(s);
    size_t w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s), row = IOSurfaceGetBytesPerRow(s);
    if (!p) return NO;
    for (int y = 1; y < 6; y++) {
        for (int x = 1; x < 6; x++)
            if (p[h * y / 6 * row + w * x / 6 * 4 + 3]) return NO;
    }
    return YES;
}

// A film that one can see through may well have pictures with nothing in them. (One that is not as wide or high as
// its place has nothing beside it.)
static BOOL solid(id picture) {
    if (CFGetTypeID((CFTypeRef)picture) != IOSurfaceGetTypeID() ||
        IOSurfaceGetPixelFormat((IOSurfaceRef)picture) != 'BGRA')
        return NO;
    IOSurfaceRef s = (IOSurfaceRef)picture;
    const uint8_t *p = IOSurfaceGetBaseAddress(s);
    size_t w = IOSurfaceGetWidth(s), h = IOSurfaceGetHeight(s), row = IOSurfaceGetBytesPerRow(s);
    if (!p) return YES;
    int across = 0, down = 0;
    for (int i = 1; i < 16; i++) {
        across += p[h / 2 * row + w * i / 16 * 4 + 3] == 255;
        down += p[h * i / 16 * row + w / 2 * 4 + 3] == 255;
    }
    return across == 15 || down == 15;
}

static void begin(struct film *f, int to) {
    NSView *v = f->up[f->depth - 1].layer.delegate;
    Class c = objc_getClass("WKWebView");
    while (v && ![v isKindOfClass:c])
        v = v.superview;
    if (CFGetTypeID((CFTypeRef)f->picture) != IOSurfaceGetTypeID() || !v.window || v.isHiddenOrHasHiddenAncestor ||
        ![v respondsToSelector:@selector(_evaluateJavaScriptWithoutUserGesture:completionHandler:)] ||
        CGRectIsEmpty(f->up[to].seen))
        return;
    end();
    still = *f;
    memset(f, 0, sizeof *f);
    hold.box = [CALayer new];
    hold.box.masksToBounds = YES;
    CALayer *in = [CALayer layer];
    in.contents = [copy((IOSurfaceRef)still.picture) autorelease];
    [hold.box addSublayer:in];
    hold.page = [v retain];
    hold.end = CACurrentMediaTime() + 3;
    for (int i = 0; i < FILMS; i++)
        hold.others[i] = films[i].host;
    int mine = ++hold.number;
    put(to);
    [v _evaluateJavaScriptWithoutUserGesture:
            @"[...document.querySelectorAll('video')].some(v => !v.paused && !v.ended && v.offsetWidth > 0)"
                           completionHandler:^(id r, NSError *e) {
                               if (hold.number == mine && !([r isKindOfClass:[NSNumber class]] && [r boolValue])) end();
                           }];
}

static void look(CFRunLoopObserverRef o, CFRunLoopActivity a, void *info) {
    double now = CACurrentMediaTime();
    for (int i = 0; i < FILMS; i++) {
        struct film *f = &films[i];
        if (!f->host) continue;
        if (now - f->when > 1) {
            forget(f);
            continue;
        }
        int k = left(f);
        if (k < 0) continue;
        if (k < f->depth - 1 && now - f->when < 0.3) begin(f, k);
        forget(f);
    }
    if (hold.box) {
        int k = MAX(left(&still), 0);
        if (now > hold.end || !hold.page.window || k == still.depth - 1)
            end();
        else if (k != hold.level || hold.box.superlayer != still.up[k].layer)
            put(k);
    }
}

// Called for each picture that is drawn, gives what to draw: `where` is its place, from the corner of the layer's
// bounds.
id SOWFilmShown(CALayer *host, id picture, CGRect *where) {
    if (!pthread_main_np()) return picture;
    static BOOL on;
    if (!on) {
        on = YES;
        CFRunLoopAddObserver(
            CFRunLoopGetMain(),
            CFRunLoopObserverCreate(NULL, kCFRunLoopBeforeTimers | kCFRunLoopBeforeWaiting, YES, -3000000, look, NULL),
            kCFRunLoopCommonModes);
    }
    struct film *f = NULL;
    for (int i = 0; i < FILMS; i++)
        if (films[i].host == host) f = &films[i];
    double now = CACurrentMediaTime();
    // Not while the layers are drawn
    if (empty(picture)) {
        if (f && now - f->when < 0.3) {
            *where = f->place;
            picture = [[f->picture retain] autorelease];
            int n = f - films;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (films[n].host == host && left(&films[n]) < 0) begin(&films[n], 0);
            });
        }
        return picture;
    }
    if (hold.box) {
        BOOL other = NO;
        for (int i = 0; i < FILMS; i++)
            if (hold.others[i] == host) other = YES;
        if (!other) {
            int n = hold.number;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                if (hold.number == n) end();
            });
        }
    }
    for (int i = 0; !f && i < FILMS; i++)
        if (!films[i].host) f = &films[i];
    if (!f) return picture;
    if (!solid(picture)) {
        forget(f);
        return picture;
    }
    CGRect r = f->place = *where;
    if (!f->host) f->host = [host retain];
    if (f->picture != picture) {
        [f->picture release];
        f->picture = [picture retain];
    }
    f->when = now;
    CGRect b = host.bounds, all = CGRectOffset(r, b.origin.x, b.origin.y),
           seen = host.masksToBounds ? CGRectIntersection(all, b) : all;
    CALayer *l = host, *u;
    int n = 0;
    for (; (u = l.superlayer) && n < DEEP; l = u, n++) {
        all = [l convertRect:all toLayer:u];
        seen = [l convertRect:seen toLayer:u];
        if (u.masksToBounds) seen = CGRectIntersection(seen, u.bounds);
        if (n >= f->depth || f->up[n].layer != u) {
            if (n < f->depth)
                [f->up[n].layer release];
            else
                f->depth = n + 1;
            f->up[n].layer = [u retain];
        }
        NSUInteger at = [u.sublayers indexOfObjectIdenticalTo:l];
        f->up[n].at = at == NSNotFound ? 0 : (unsigned)at;
        f->up[n].below = at && at != NSNotFound ? u.sublayers[at - 1] : nil;
        f->up[n].all = all;
        f->up[n].seen = seen;
        if ([u.delegate isKindOfClass:[NSView class]]) {
            n++;
            break;
        }
    }
    for (int i = n; i < f->depth; i++)
        [f->up[i].layer release];
    f->depth = n;
    if (!n || ![f->up[n - 1].layer.delegate isKindOfClass:[NSView class]]) forget(f);
    return picture;
}
