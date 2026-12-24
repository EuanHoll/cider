// Pages change parts of themselves that the window does not show: a film plays further down, a row of logos slides by
// above. Each of those changes had the whole window drawn again, 60 times a second, to show the same as before
// (figma.com at rest). Here it is known which layers the last picture showed: when a page's layer changes that was
// not to be seen then and is not to be seen now, there is nothing to draw. All of it is there when it comes into
// view, as what brings it there is a change that does show. The same for WebKit's own movements, which ask for one
// picture after the other.
#import "sow.h"
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>
#include <OpenGL/gl.h>
#include <pthread.h>

@interface CALayer (SOWUnseen)
- (id)_context;
- (BOOL)_hasAnyAnimations;
- (NSArray *)presentationModifiers;
- (CALayer *)layer;
- (void)startTimerIfNeeded;
@end

// As in Darling's CARenderer.m
typedef struct {
    double projection[16];
    GLint viewport[4];
    double loaded[16];
    BOOL valid;
} Frame;

extern id SOWAnimated(CALayer *layer, NSString *path, id value, CFTimeInterval now); // animations.m
static const CGFloat room = 300; // a blur or a shadow reaches further than its layer

// The layers of the picture that is being drawn and all they are in; the window that will be drawn anyway
static char SHOWN;
static CFMutableSetRef shown;
static id asked;

// What moves a layer: WebKit's values for this moment count; Core Animation's own can change anything (NO: who
// knows).
static BOOL current(CALayer *l, double now, CATransform3D *t, float *opacity) {
    *t = l.transform;
    *opacity = l.opacity;
    if (l.presentationModifiers.count) {
        *t = [SOWAnimated(l, @"transform", [NSValue valueWithCATransform3D:*t], now) CATransform3DValue];
        *opacity = [SOWAnimated(l, @"opacity", @(*opacity), now) floatValue];
    }
    return !(t->m14 || t->m24 || t->m34) && ![l _hasAnyAnimations];
}

static void (*old_layer)(id, SEL, CALayer *, double, CGFloat, BOOL, const double *, Frame *, void *);

static void layer(id self, SEL s, CALayer *l, double now, CGFloat above, BOOL flipped, const double *parent, Frame *f,
                  void *clip) {
    CFMutableSetRef was = shown;
    id c;
    if (!pthread_main_np()) {
        old_layer(self, s, l, now, above, flipped, parent, f, clip);
        return;
    }
    if (!l.superlayer && (c = [l _context]) && [c layer] == l) {
        if (!(shown = (CFMutableSetRef)objc_getAssociatedObject(c, &SHOWN))) {
            shown = CFSetCreateMutable(NULL, 0, NULL);
            objc_setAssociatedObject(c, &SHOWN, (id)shown, OBJC_ASSOCIATION_RETAIN);
            CFRelease(shown);
        }
        CFSetRemoveAllValues(shown);
        asked = nil;
    }
    if (shown && !l.hidden) {
        CATransform3D t;
        float opacity;
        BOOL there = !current(l, now, &t, &opacity);
        if (!there && opacity > 0) {
            CGRect b = l.bounds;
            CGPoint a = l.anchorPoint, p = l.position;
            const double *q = f->projection;
            double x0 = INFINITY, y0 = INFINITY, x1 = -INFINITY, y1 = -INFINITY;
            for (int i = 0; i < 4 && !there; i++) {
                double x = ((i & 1) - a.x) * b.size.width, y = ((i >> 1) - a.y) * b.size.height,
                       v[3] = {t.m11 * x + t.m21 * y + t.m41 + p.x, t.m12 * x + t.m22 * y + t.m42 + p.y,
                               t.m13 * x + t.m23 * y + t.m43},
                       w[4], o[4];
                for (int k = 0; k < 4; k++)
                    w[k] = parent[k] * v[0] + parent[4 + k] * v[1] + parent[8 + k] * v[2] + parent[12 + k];
                for (int k = 0; k < 4; k++)
                    o[k] = q[k] * w[0] + q[4 + k] * w[1] + q[8 + k] * w[2] + q[12 + k] * w[3];
                if (o[3] <= 0) {
                    there = YES;
                } else {
                    x = (o[0] / o[3] + 1) / 2 * f->viewport[2];
                    y = (o[1] / o[3] + 1) / 2 * f->viewport[3];
                    x0 = MIN(x0, x);
                    x1 = MAX(x1, x);
                    y0 = MIN(y0, y);
                    y1 = MAX(y1, y);
                }
            }
            if (!there) there = !(x1 < -room || y1 < -room || x0 > f->viewport[2] + room || y0 > f->viewport[3] + room);
        }
        if (there) {
            for (CALayer *k = l; k && !CFSetContainsValue(shown, k); k = k.superlayer)
                CFSetAddValue(shown, k);
        }
    }
    old_layer(self, s, l, now, above, flipped, parent, f, clip);
    shown = was;
}

// The same without drawing. `m`: from what the layer is in to the window; then, for box(), from its own box, and
// after inner() from what its layers' places are given in.
typedef struct {
    CGAffineTransform m;
    CGRect window;
    double now;
    int left;
} Look;

static BOOL into(CALayer *l, Look *k, CGAffineTransform *m, float *opacity) {
    CATransform3D t;
    if (!current(l, k->now, &t, opacity)) return NO;
    CGSize b = l.bounds.size;
    CGPoint a = l.anchorPoint, p = l.position;
    *m = CGAffineTransformTranslate(
        CGAffineTransformConcat(CGAffineTransformMake(t.m11, t.m12, t.m21, t.m22, t.m41 + p.x, t.m42 + p.y), *m),
        -a.x * b.width, -a.y * b.height);
    return YES;
}

static BOOL box(CALayer *l, Look *k, CGAffineTransform m) {
    return CGRectIntersectsRect(
        CGRectInset(CGRectApplyAffineTransform((CGRect){.size = l.bounds.size}, m), -room, -room), k->window);
}

static BOOL inner(CALayer *l, CGAffineTransform *m) {
    if (!CATransform3DIsIdentity(l.sublayerTransform)) return NO;
    CGRect b = l.bounds;
    if (l.geometryFlipped) *m = CGAffineTransformScale(CGAffineTransformTranslate(*m, 0, b.size.height), 1, -1);
    *m = CGAffineTransformTranslate(*m, -b.origin.x, -b.origin.y);
    return YES;
}

// Is any of it in the window? Too many layers: probably, as looking would cost more than drawing.
static BOOL within(CALayer *l, Look *k, CGAffineTransform m) {
    float o;
    if (l.hidden) return NO;
    if (--k->left < 0 || !into(l, k, &m, &o)) return YES;
    if (o <= 0) return NO;
    if (box(l, k, m)) return YES;
    NSArray *all = l.masksToBounds ? nil : l.sublayers;
    if (!all.count) return NO;
    if (!inner(l, &m)) return YES;
    for (CALayer *c in all)
        if (within(c, k, m)) return YES;
    return NO;
}

// A film lies in layers of its own
static BOOL ofPage(CALayer *l) {
    for (int i = 0; l && i < 4; i++, l = l.superlayer)
        if ([l valueForKey:@"WKRemoteLayerTreeNode"]) return YES;
    return NO;
}

@interface SOWUnseen : NSObject
@end

@implementation SOWUnseen

// Should any of this be wrong for once, it is right again after a second
+ (void)later:(id)context {
    [context startTimerIfNeeded];
}

@end

// On the main thread, after a layer has changed: need the window not be drawn for it?
static BOOL unseen(CALayer *self, id c) {
    CFSetRef last = (CFSetRef)objc_getAssociatedObject(c, &SHOWN);
    if (!last || CFSetContainsValue(last, self) || !ofPage(self)) return NO;
    // Else it is in a layer that masks others
    CALayer *way[64];
    int n = 0;
    for (CALayer *l = self.superlayer; l; l = l.superlayer) {
        if (n == 64) return NO;
        way[n++] = l;
    }
    if (!n || way[n - 1] != [c layer]) return NO;
    Look k = {.now = CACurrentMediaTime(), .left = 300};
    CGAffineTransform m = CGAffineTransformIdentity;
    float o;
    BOOL seen = YES;
    while (n-- && seen) {
        CALayer *l = way[n];
        if (!into(l, &k, &m, &o)) return NO;
        if (!l.superlayer) k.window = CGRectApplyAffineTransform((CGRect){.size = l.bounds.size}, m);
        if (l.hidden || o <= 0 || (l.masksToBounds && !box(l, &k, m)))
            seen = NO;
        else if (!inner(l, &m))
            return NO;
    }
    return !seen || !within(self, &k, m);
}

BOOL SOWUnseenChange(CALayer *self) {
    if (!old_layer) return NO;
    id c = [self _context];
    if (!c || c == asked) return NO;
    if (!unseen(self, c)) {
        asked = c;
        return NO;
    }
    static char LATER;
    double now = CACurrentMediaTime();
    if (now > [objc_getAssociatedObject(c, &LATER) doubleValue]) {
        objc_setAssociatedObject(c, &LATER, @(now + 1), OBJC_ASSOCIATION_RETAIN);
        [SOWUnseen performSelector:@selector(later:) withObject:c afterDelay:1 inModes:@[ NSRunLoopCommonModes ]];
    }
    return YES;
}

// Nobody has asked for a picture since the last one, but something moves: does it show? What draws for itself always
// does.
static BOOL moving(CALayer *l, Look *k, CGAffineTransform m, CFSetRef last) {
    static Class own, metal;
    if (!own) {
        own = objc_getClass("CAOpenGLLayer");
        metal = objc_getClass("CAMetalLayer");
    }
    if ([l isKindOfClass:own] || [l isKindOfClass:metal] || l.mask) return YES;
    float o;
    if (l.presentationModifiers.count) return CFSetContainsValue(last, l) || within(l, k, m);
    if (!into(l, k, &m, &o)) return YES;
    NSArray *all = l.sublayers;
    if (!all.count) return NO;
    if (!inner(l, &m)) return YES;
    for (CALayer *c in all)
        if (moving(c, k, m, last)) return YES;
    return NO;
}

BOOL SOWNothingMoves(id context) {
    CFSetRef last = (CFSetRef)objc_getAssociatedObject(context, &SHOWN);
    CALayer *root = [context layer];
    if (!old_layer || !last || !root || context == asked) return NO;
    Look k = {.now = CACurrentMediaTime(), .left = 1000};
    float o;
    CGAffineTransform m = CGAffineTransformIdentity;
    if (!into(root, &k, &m, &o)) return NO;
    k.window = CGRectApplyAffineTransform((CGRect){.size = root.bounds.size}, m);
    return !moving(root, &k, CGAffineTransformIdentity, last);
}

__attribute__((constructor)) static void start(void) {
    if (!objc_getClass("BrowserWindow") || SOWOldWay("unseen")) return;
    Method m = class_getInstanceMethod(
        objc_getClass("CARenderer"),
        sel_getUid("_renderLayer:currentTime:parentOpacity:parentFlipped:parentMatrix:frame:clip:"));
    if (m && [CALayer instancesRespondToSelector:@selector(_hasAnyAnimations)] &&
        [CALayer instancesRespondToSelector:@selector(presentationModifiers)] &&
        [CALayer instancesRespondToSelector:@selector(_context)])
        old_layer = (void *)method_setImplementation(m, (IMP)layer);
}
