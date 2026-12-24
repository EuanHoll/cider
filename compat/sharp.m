// Views stand on whole pixels. AppKit rounds what Auto Layout works out; Darling keeps 354.214, and then each picture
// was spread over its neighbouring
// pixels: soft text and icons, on Safari's start page in more than half of all places. A view's layer is moved to the
// nearest pixel here, with all in it, unless it or something around it is moving. Pages have no views in them: what
// their scripts move by parts of a pixel stays smooth.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#include <OpenGL/gl.h>

@interface CALayer (SOWSharp)
- (BOOL)_hasAnyAnimations;
- (NSArray *)presentationModifiers;
- (CGSize)_texturePixelSize;
@end

// As in Darling's CARenderer.m
typedef struct {
    double projection[16];
    GLint viewport[4];
    double loaded[16];
    BOOL valid;
} Frame;

static __thread BOOL moving;

static BOOL straight(const double *m, const Frame *f) {
    const double *p = f->projection;
    return fabs(m[1]) + fabs(m[4]) + fabs(m[3]) + fabs(m[7]) + fabs(p[1]) + fabs(p[4]) + fabs(p[3]) + fabs(p[7]) +
                   fabs(p[11]) <
               1e-9 &&
           fabs(m[15] - 1) < 1e-9 && fabs(p[15] - 1) < 1e-9 && p[0] && p[5];
}

static void (*old_layer)(id, SEL, CALayer *, double, CGFloat, BOOL, const double *, Frame *, void *);

static void layer(id self, SEL s, CALayer *l, double now, CGFloat above, BOOL flipped, const double *parent, Frame *f,
                  void *clip) {
    BOOL was = moving;
    if (!moving) moving = [l _hasAnyAnimations] || l.presentationModifiers.count;
    double m[16];
    if (!moving && !l.hidden && [(id)l.delegate isKindOfClass:[NSView class]] && CATransform3DIsIdentity(l.transform) &&
        straight(parent, f)) {
        CGPoint p = l.position, a = l.anchorPoint;
        CGSize size = l.bounds.size;
        double kx = f->projection[0] * f->viewport[2] / 2, ky = f->projection[5] * f->viewport[3] / 2;
        double x = (parent[0] * (p.x - a.x * size.width) + parent[12]) * kx +
                   (f->projection[12] + 1) * f->viewport[2] / 2,
               y = (parent[5] * (p.y - a.y * size.height) + parent[13]) * ky +
                   (f->projection[13] + 1) * f->viewport[3] / 2;
        double dx = floor(x + 0.5 + 1e-6) - x, dy = floor(y + 0.5 + 1e-6) - y;
        if ((fabs(dx) > 1e-4 || fabs(dy) > 1e-4) && isfinite(dx + dy)) {
            memcpy(m, parent, sizeof m);
            m[12] += dx / kx;
            m[13] += dy / ky;
            parent = m;
        }
    }
    old_layer(self, s, l, now, above, flipped, parent, f, clip);
    moving = was;
}

// A view 115.493 wide has a picture of 116: it is shown as it is, not squeezed.
static void (*old_contents)(id, SEL, CALayer *, CGRect, CGFloat, BOOL, BOOL, const double *, Frame *, double);

static void contents(id self, SEL s, CALayer *l, CGRect b, CGFloat opacity, BOOL flipped, BOOL animated,
                     const double *m, Frame *f, double now) {
    id c = l.contents;
    if (c && !animated && !moving && [(id)l.delegate isKindOfClass:[NSView class]] &&
        CFGetTypeID((CFTypeRef)c) == CGImageGetTypeID()) {
        CGFloat k = l.contentsScale ?: 1, w = CGImageGetWidth((CGImageRef)c) / k,
                h = CGImageGetHeight((CGImageRef)c) / k;
        if (w >= b.size.width && w - b.size.width < 1 / k) b.size.width = w;
        if (h > b.size.height && h - b.size.height < 1 / k) b.size.height = h;
    }
    old_contents(self, s, l, b, opacity, flipped, animated, m, f, now);
}

__attribute__((constructor)) static void start(void) {
    if (!objc_getClass("BrowserWindow")) return;
    Class c = objc_getClass("CARenderer");
    Method m = class_getInstanceMethod(
               c, sel_getUid("_renderLayer:currentTime:parentOpacity:parentFlipped:parentMatrix:frame:clip:")),
           d = class_getInstanceMethod(
               c, sel_getUid("_drawContentsOfLayer:bounds:opacity:flipped:hasAnimations:matrix:frame:atTime:"));
    if (m && d) {
        old_layer = (void *)method_setImplementation(m, (IMP)layer);
        old_contents = (void *)method_setImplementation(d, (IMP)contents);
    }
}
