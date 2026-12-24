// What lies under a point. Darling's CALayer has no containsPoint:, hitTest: or presentationLayer. With the first
// WebKit finds the box that a turn of the wheel is for, and whether the page wants to hear of it: every box of a page
// that scrolls by itself (all of Twitch is one) stood still, and no page got a "wheel" event. WebKit goes down the
// whole tree for that, layer by layer. Darling's way from a layer to its neighbour leads over the root of the tree,
// twice, so the step from a layer to one of its own is made here directly.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
extern id SOWAnimated(CALayer *layer, NSString *path, id value, CFTimeInterval now); // animations.m

@interface CALayer (SOWShown)
- (BOOL)_hasAnyAnimations;
- (NSArray *)presentationModifiers;
@end

// A layer as it is seen now, while it moves
@interface SOWShownLayer : CALayer {
@public
    CALayer *model;
}
@end

@implementation SOWShownLayer

- (void)dealloc {
    [model release];
    [super dealloc];
}

- (id)modelLayer {
    return model;
}

- (id)presentationLayer {
    return self;
}

- (id)superlayer {
    return [[model superlayer] presentationLayer];
}

@end

static BOOL flat(CATransform3D m) {
    return !m.m13 && !m.m14 && !m.m23 && !m.m24 && !m.m31 && !m.m32 && !m.m34 && m.m33 == 1 && m.m44 == 1;
}

static CGPoint (*old_from)(CALayer *, SEL, CGPoint, CALayer *);

static CGPoint from(CALayer *self, SEL s, CGPoint p, CALayer *layer) {
    static Class shown;
    if (!shown) shown = [SOWShownLayer class];
    CALayer *self_ = object_getClass(self) == shown ? ((SOWShownLayer *)self)->model : self,
            *of = object_getClass(layer) == shown ? ((SOWShownLayer *)layer)->model : layer;
    CATransform3D m;
    if (!of || self_.superlayer != of || self.geometryFlipped || !flat(m = self.transform) ||
        !CATransform3DIsIdentity(of.sublayerTransform))
        return old_from(self_, s, p, of);
    CGRect b = self.bounds;
    CGPoint a = self.anchorPoint, at = self.position;
    p.x -= at.x;
    p.y -= at.y;
    if (!CATransform3DIsIdentity(m)) {
        CGAffineTransform t = {m.m11, m.m12, m.m21, m.m22, m.m41, m.m42};
        if (t.a * t.d == t.b * t.c) return old_from(self_, s, p, of);
        p = CGPointApplyAffineTransform(p, CGAffineTransformInvert(t));
    }
    return CGPointMake(p.x + a.x * b.size.width + b.origin.x, p.y + a.y * b.size.height + b.origin.y);
}

static BOOL contains(CALayer *self, SEL s, CGPoint p) { return CGRectContainsPoint(self.bounds, p); }

// p is in the coordinates of the layer above
static id hit(CALayer *self, SEL s, CGPoint p) {
    if (self.hidden || self.opacity <= 0) return nil;
    CALayer *up = self.superlayer;
    if (up) {
        p = [self convertPoint:p fromLayer:up];
    } else {
        CGRect f = self.frame, b = self.bounds;
        p.x += b.origin.x - f.origin.x;
        p.y += b.origin.y - f.origin.y;
    }
    BOOL in = [self containsPoint:p];
    if (self.masksToBounds && !in) return nil;
    NSArray *l = [[self.sublayers copy] autorelease];
    CALayer *best = nil;
    CGFloat z = 0;
    // The last one lies on top, unless another is nearer
    for (CALayer *c in l.reverseObjectEnumerator) {
        if (!best || c.zPosition > z) {
            CALayer *h = [c hitTest:p];
            if (h) {
                best = h;
                z = c.zPosition;
            }
        }
    }
    return best ?: in ? self : nil;
}

static id presentation(CALayer *self, SEL s) {
    if (![self _hasAnyAnimations] && !self.presentationModifiers.count) return self; // it is seen as it is
    double now = CACurrentMediaTime();
    SOWShownLayer *l = [[SOWShownLayer new] autorelease];
    l->model = [self retain];
#define VALUE(name) [l setValue:SOWAnimated(self, @ #name, [self valueForKey:@ #name], now) forKey:@ #name]
    l.anchorPoint = self.anchorPoint;
    l.sublayerTransform = self.sublayerTransform;
    l.geometryFlipped = self.geometryFlipped;
    l.masksToBounds = self.masksToBounds;
    l.hidden = self.hidden;
    l.zPosition = self.zPosition;
    VALUE(bounds);
    VALUE(position);
    VALUE(transform);
    id o = SOWAnimated(self, @"opacity", @(self.opacity), now);
    l.opacity = [o floatValue];
    return l;
}

static id model(id self, SEL s) { return self; }

__attribute__((constructor)) static void start(void) {
    Class c = objc_getClass("CALayer");
    if (!c) return;
    Method m = class_getInstanceMethod(c, @selector(convertPoint:fromLayer:));
    // Says no once Darling has its own
    if (class_addMethod(c, @selector(containsPoint:), (IMP)contains, "c@:{CGPoint=dd}") && m)
        old_from = (void *)method_setImplementation(m, (IMP)from);
    class_addMethod(c, @selector(hitTest:), (IMP)hit, "@@:{CGPoint=dd}");
    class_addMethod(c, @selector(modelLayer), (IMP)model, "@@:");
    class_addMethod(c, @selector(presentationLayer), (IMP)presentation, "@@:");
}
