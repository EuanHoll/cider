// Movement of layers. Darling's renderer only looks for animations under the names Core Animation gives its own
// ("opacity", "position"), and never moves a transform. CSS animations and transitions of transform, opacity and
// filter come in one of two ways: as such animations, under WebKit's names and in groups, or as "presentation
// modifiers", whose values WebKit changes for each picture; Darling keeps those without looking. So nothing moved.
// Here the renderer sees the values of the moment.
#import "sow.h"
#import <QuartzCore/CALayer.h>
#import <QuartzCore/CAAnimation.h>
#import <QuartzCore/CATransform3D.h>

@interface NSObject (SOWAnimation)
- (CGFloat)_solveForInput:(CGFloat)t;
- (BOOL)_hasAnyAnimations;
- (NSArray *)presentationModifiers;
- (id)_context;
- (void)startTimerIfNeeded;
- (BOOL)additive;
@end

// Where a spring is after a time: 0 at its start, 1 at rest.
@protocol SOWSpring
- (CGFloat)mass;
- (CGFloat)stiffness;
- (CGFloat)damping;
- (CGFloat)initialVelocity;
@end

static double spring(id<SOWSpring> a, double t) {
    double m = a.mass > 0 ? a.mass : 1, k = a.stiffness > 0 ? a.stiffness : 100, w = sqrt(k / m),
           z = a.damping / (2 * sqrt(k * m)), v = a.initialVelocity;
    if (z >= .999) return 1 - exp(-w * t) * (1 + (w - v) * t);
    double d = w * sqrt(1 - z * z);
    return 1 - exp(-z * w * t) * (cos(d * t) + (z * w - v) / d * sin(d * t));
}

// How far an animation is: 0 to 1, after repeats and reversing. local: the time in it, for the members of a group.
// NO: it shows nothing now.
static BOOL progress(CAAnimation *a, CFTimeInterval now, BOOL member, double *at, CFTimeInterval *local) {
    double once = a.duration, all = once * (a.autoreverses ? 2 : 1),
           end = a.repeatDuration > 0 ? a.repeatDuration : all * (a.repeatCount > 0 ? a.repeatCount : 1),
           t = a.timeOffset;
    if (once <= 0) return NO;
    // Without a beginning it waits for its first picture; without speed it is held
    if (a.speed && (member || a.beginTime)) t += (now - a.beginTime) * a.speed;
    NSString *fill = a.fillMode;
    BOOL both = [fill isEqual:kCAFillModeBoth];
    if (t < 0) {
        if (!both && ![fill isEqual:kCAFillModeBackwards]) return NO;
        t = 0;
    }
    BOOL over = t >= end;
    if (over) {
        if (t > end && !both && ![fill isEqual:kCAFillModeForwards]) return NO;
        t = end;
    }
    double r = fmod(t, all);
    if (over && end > 0 && r < 1e-9) r = all;
    if (r > once) r = all - r;
    *local = r;
    r /= once;
    *at = [a isKindOfClass:objc_getClass("CASpringAnimation")] && [a respondsToSelector:@selector(stiffness)]
              ? spring((id)a, *local)
          : a.timingFunction ? [a.timingFunction _solveForInput:r]
                             : r;
    return YES;
}

typedef struct {
    double x, y, turn, skew, width, height;
} Parts;

// A flat one taken apart: scaled, leaned, turned, moved
static BOOL parts(CATransform3D m, Parts *p) {
    if (m.m13 || m.m14 || m.m23 || m.m24 || m.m31 || m.m32 || m.m34 || m.m43 || m.m33 != 1 || m.m44 != 1) return NO;
    double a = m.m11, b = m.m12, c = m.m21, d = m.m22, det = a * d - b * c;
    p->x = m.m41;
    p->y = m.m42;
    p->width = hypot(a, b);
    if (fabs(det) < 1e-9 || !p->width) return NO;
    p->turn = atan2(b, a);
    p->height = det / p->width;
    p->skew = (a * c + b * d) / det;
    return YES;
}

static CATransform3D whole(Parts p) {
    CATransform3D lean = CATransform3DIdentity;
    lean.m21 = p.skew;
    CATransform3D m = CATransform3DConcat(CATransform3DMakeScale(p.width, p.height, 1), lean);
    return CATransform3DConcat(CATransform3DConcat(m, CATransform3DMakeRotation(p.turn, 0, 0, 1)),
                               CATransform3DMakeTranslation(p.x, p.y, 0));
}

static id between(id a, id b, double t) {
    if (!a || !b || t == 0) return a ?: b;
    if (t == 1) return b;
    if ([a isKindOfClass:NSNumber.class] && [b isKindOfClass:NSNumber.class])
        return @([a doubleValue] + ([b doubleValue] - [a doubleValue]) * t);
    if ([a isKindOfClass:NSArray.class] && [b isKindOfClass:NSArray.class] && [a count] == [b count]) {
        NSMutableArray *r = [NSMutableArray array];
        for (NSUInteger i = 0; i < [a count]; i++)
            [r addObject:between(a[i], b[i], t)];
        return r;
    }
    if (![a isKindOfClass:NSValue.class] || ![b isKindOfClass:NSValue.class] || strcmp([a objCType], [b objCType]))
        return t < .5 ? a : b;
    NSUInteger n = 0;
    NSGetSizeAndAlignment([a objCType], &n, NULL);
    if (n == sizeof(CATransform3D)) {
        CATransform3D x = [a CATransform3DValue], y = [b CATransform3DValue];
        Parts p, q;
        if (parts(x, &p) && parts(y, &q)) { // the short way round
            double turn = remainder(q.turn - p.turn, 2 * M_PI), *u = (double *)&p, *v = (double *)&q;
            for (int i = 0; i < 6; i++)
                if (u + i != &p.turn) u[i] += (v[i] - u[i]) * t;
            p.turn += turn * t;
            return [NSValue valueWithCATransform3D:whole(p)];
        }
        CGFloat *u = (CGFloat *)&x, *v = (CGFloat *)&y;
        for (int i = 0; i < 16; i++)
            u[i] += (v[i] - u[i]) * t;
        return [NSValue valueWithCATransform3D:x];
    }
    if ((n == sizeof(CGPoint) || n == sizeof(CGRect)) && strchr([a objCType], 'd')) { // a place, a size or both
        CGFloat x[4], y[4];
        [a getValue:x];
        [b getValue:y];
        for (NSUInteger i = 0; i < n / sizeof *x; i++)
            x[i] += (y[i] - x[i]) * t;
        return [NSValue valueWithBytes:x objCType:[a objCType]];
    }
    // CAColorMatrix
    if (n == 20 * sizeof(float)) {
        float x[20], y[20];
        [a getValue:x];
        [b getValue:y];
        for (int i = 0; i < 20; i++)
            x[i] += (y[i] - x[i]) * t;
        return [NSValue valueWithBytes:x objCType:[a objCType]];
    }
    return t < .5 ? a : b;
}

// "rotateZ" and a number make a transform
static id shaped(CAPropertyAnimation *a, id v) {
    NSString *f = [(id)a.valueFunction name];
    if (!f || !v) return v;
    NSArray *l = [v isKindOfClass:NSArray.class] ? v : nil;
    double x = l ? [l[0] doubleValue] : [v doubleValue], y = l.count > 1 ? [l[1] doubleValue] : 0,
           z = l.count > 2 ? [l[2] doubleValue] : 0;
    CATransform3D m = CATransform3DIdentity;
    if ([f hasPrefix:@"rotate"]) {
        m = CATransform3DMakeRotation(x, [f hasSuffix:@"X"], [f hasSuffix:@"Y"], [f hasSuffix:@"Z"]);
    } else if ([f isEqual:@"scale"]) {
        m = CATransform3DMakeScale(x, y, l.count > 2 ? z : 1);
    } else if ([f isEqual:@"translate"]) {
        m = CATransform3DMakeTranslation(x, y, z);
    } else if ([f hasPrefix:@"scale"]) {
        m = CATransform3DMakeScale([f hasSuffix:@"X"] ? x : 1, [f hasSuffix:@"Y"] ? x : 1, [f hasSuffix:@"Z"] ? x : 1);
    } else if ([f hasPrefix:@"translate"]) {
        m = CATransform3DMakeTranslation([f hasSuffix:@"X"] ? x : 0, [f hasSuffix:@"Y"] ? x : 0,
                                         [f hasSuffix:@"Z"] ? x : 0);
    }
    return [NSValue valueWithCATransform3D:m];
}

static id add(id v, id to) {
    if ([to isKindOfClass:NSNumber.class]) return @([v doubleValue] + [to doubleValue]);
    BOOL matrices =
        [to isKindOfClass:NSValue.class] && [v isKindOfClass:NSValue.class] && ![v isKindOfClass:NSNumber.class];
    return matrices
               ? [NSValue valueWithCATransform3D:CATransform3DConcat([v CATransform3DValue], [to CATransform3DValue])]
               : v;
}

static id apply(CAAnimation *a, NSString *path, id value, CFTimeInterval now, BOOL member) {
    double t;
    CFTimeInterval local;
    BOOL group = [a isKindOfClass:CAAnimationGroup.class];
    if (!group && (![a isKindOfClass:CAPropertyAnimation.class] || ![((CAPropertyAnimation *)a).keyPath isEqual:path]))
        return value;
    if (!progress(a, now, member, &t, &local)) return value;
    if (group) {
        for (CAAnimation *k in ((CAAnimationGroup *)a).animations)
            value = apply(k, path, value, local, YES);
        return value;
    }
    id v = nil;
    if ([a isKindOfClass:CABasicAnimation.class]) {
        CABasicAnimation *b = (id)a;
        v = between(b.fromValue ?: value, b.toValue ?: value, t);
    } else if ([a isKindOfClass:CAKeyframeAnimation.class]) {
        CAKeyframeAnimation *k = (id)a;
        NSArray *l = k.values, *times = k.keyTimes;
        NSUInteger n = l.count, i = 0;
        if (!n) return value;
        if (n == 1) {
            v = l[0];
        } else {
#define TIME(i) (times.count == n ? [times[i] doubleValue] : (double)(i) / (n - 1))
            while (i + 2 < n && t >= TIME(i + 1))
                i++;
            double x = TIME(i), y = TIME(i + 1), u = y > x ? (t - x) / (y - x) : 1;
            u = MAX(0, MIN(1, u));
            if (i < k.timingFunctions.count) u = [k.timingFunctions[i] _solveForInput:u];
            if ([k.calculationMode isEqual:kCAAnimationDiscrete]) u = u < 1 ? 0 : 1;
            v = between(l[i], l[i + 1], u);
        }
    }
    v = shaped((id)a, v);
    if (!v) return value;
    if (((CAPropertyAnimation *)a).additive) v = add(v, value);
    return v;
}

// The value of a layer's property at this moment.
id SOWAnimated(CALayer *layer, NSString *path, id value, CFTimeInterval now) {
    NSArray *keys = layer.animationKeys;
    if (keys.count > 1) {
        keys = [keys sortedArrayUsingComparator:^(id a, id b) {
            BOOL x = NO, y = NO;
            id p = [layer animationForKey:a], q = [layer animationForKey:b];
            if ([p isKindOfClass:CAPropertyAnimation.class]) x = [p isAdditive];
            if ([q isKindOfClass:CAPropertyAnimation.class]) y = [q isAdditive];
            return x != y ? (x ? NSOrderedDescending : NSOrderedAscending) : [a compare:b options:NSNumericSearch];
        }];
    }
    // That one Darling does itself
    for (NSString *key in keys) {
        if (![key isEqual:path] || ![path isEqual:@"opacity"])
            value = apply([layer animationForKey:key], path, value, now, NO);
    }
    for (id m in layer.presentationModifiers) {
        if ([m isEnabled] && [[m keyPath] isEqual:path] && [m value])
            value = [m additive] ? add([m value], value) : [m value];
    }
    return value;
}

extern __thread double SOWPictureTime; // frames.m
static volatile double last_picture;   // the time of the picture that was drawn last
static __thread CALayer *shown;
static __thread BOOL turns, fades;
static __thread CATransform3D turned;
static __thread float faded;
static CATransform3D (*old_transform)(id, SEL);

static CATransform3D transform(id self, SEL s) { return self == shown && turns ? turned : old_transform(self, s); }

static float (*old_opacity)(id, SEL);

static float opacity(id self, SEL s) { return self == shown && fades ? faded : old_opacity(self, s); }

static void (*old_layer)(id, SEL, CALayer *, CFTimeInterval, CGFloat, BOOL, const double *, void *, void *);

static void layer(id self, SEL s, CALayer *l, CFTimeInterval now, CGFloat above, BOOL flipped, const double *parent,
                  void *frame, void *clip) {
    if (SOWPictureTime) now = SOWPictureTime;
    last_picture = now;
    if (l == shown || (![l _hasAnyAnimations] && !l.presentationModifiers.count)) {
        old_layer(self, s, l, now, above, flipped, parent, frame, clip);
        return;
    }
    CATransform3D m = old_transform(l, @selector(transform));
    float o = old_opacity(l, @selector(opacity));
    NSValue *base = [NSValue valueWithCATransform3D:m], *v = SOWAnimated(l, @"transform", base, now);
    NSNumber *w = SOWAnimated(l, @"opacity", nil, now);
    // A place that is animated under another name than Core Animation's own, or in a group, like the address that
    // slides to the middle of its field: as a move by the difference.
    NSValue *from = [l animationForKey:@"position"] ? nil : [NSValue valueWithPoint:NSPointFromCGPoint(l.position)],
            *to = from ? SOWAnimated(l, @"position", from, now) : nil;
    if (to != from) {
        NSPoint p = to.pointValue;
        CGPoint q = l.position;
        v = [NSValue valueWithCATransform3D:CATransform3DConcat([v CATransform3DValue],
                                                                CATransform3DMakeTranslation(p.x - q.x, p.y - q.y, 0))];
    }
    CALayer *was = shown;
    BOOL t0 = turns, f0 = fades;
    CATransform3D m0 = turned;
    float o0 = faded;
    shown = l;
    turns = v != base;
    if (turns) turned = [v CATransform3DValue];
    fades = w != nil;
    faded = w ? MAX(0, MIN(1, w.floatValue)) : o;
    old_layer(self, s, l, now, above, flipped, parent, frame, clip);
    shown = was;
    turns = t0;
    fades = f0;
    turned = m0;
    faded = o0;
}

// An animation that does not say where it starts begins with what the layer shows. Darling began at zero: the bar
// under the address of a page that loads started at the left again with each step, and was thin until its end. The
// program may give the layer its new value before it adds the animation, so the value from before the last picture is
// kept.
static char KEPT, FILLED;

static id now_shown(CALayer *l, NSString *path) {
    return SOWAnimated(l, path, [l valueForKey:path], CACurrentMediaTime());
}

static void keep(CALayer *l, NSString *path) {
    if (!l.superlayer || l.hidden) return;
    double at = last_picture;
    NSMutableDictionary *k = objc_getAssociatedObject(l, &KEPT);
    NSArray *old = k[path];
    if (old && [old[0] doubleValue] == at) return;
    id v = now_shown(l, path);
    if (!v) return;
    if (!k) objc_setAssociatedObject(l, &KEPT, k = [NSMutableDictionary dictionary], OBJC_ASSOCIATION_RETAIN);
    k[path] = @[ @(at), v ];
}

static void (*old_bounds)(id, SEL, CGRect);

static void setBounds(CALayer *self, SEL s, CGRect r) {
    if (!CGRectEqualToRect(r, self.bounds)) keep(self, @"bounds");
    old_bounds(self, s, r);
}

static void (*old_position)(id, SEL, CGPoint);

static void setPosition(CALayer *self, SEL s, CGPoint p) {
    if (!CGPointEqualToPoint(p, self.position)) keep(self, @"position");
    old_position(self, s, p);
}

static void (*old_setOpacity)(id, SEL, float);

static void setOpacity(CALayer *self, SEL s, float o) {
    if (o != old_opacity(self, @selector(opacity))) keep(self, @"opacity");
    old_setOpacity(self, s, o);
}

static void (*old_animate)(id, SEL, CAAnimation *, NSString *);

static void animate(CALayer *self, SEL s, CAAnimation *a, NSString *key) {
    if ([a isKindOfClass:CABasicAnimation.class] && ![a isKindOfClass:NSClassFromString(@"CASpringAnimation")]) {
        CABasicAnimation *b = (id)a;
        NSString *path = b.keyPath;
        if ((!b.fromValue || objc_getAssociatedObject(b, &FILLED)) && !b.byValue && !b.additive &&
            [@[ @"bounds", @"position", @"opacity" ] containsObject:path ?: @""]) {
            NSArray *k = ((NSDictionary *)objc_getAssociatedObject(self, &KEPT))[path];
            b.fromValue = k && [k[0] doubleValue] == last_picture ? k[1] : now_shown(self, path);
            objc_setAssociatedObject(b, &FILLED, @YES, OBJC_ASSOCIATION_RETAIN);
        }
    }
    old_animate(self, s, a, key);
}

// The bar lies in a view as large as the address field, which on a Mac has the field's round ends.
static void (*old_showBar)(id, SEL, BOOL);

static void showBar(NSView *self, SEL s, BOOL hide) {
    old_showBar(self, s, hide);
    if (hide) return;
    Ivar i = class_getInstanceVariable([self class], "_progressFillLayerClipView");
    CALayer *l = i ? [object_getIvar(self, i) layer] : nil;
    l.cornerRadius = l.bounds.size.height / 2;
    l.masksToBounds = YES;
}

// While there are any, one picture after the other
static BOOL (*old_active)(id, SEL);

static BOOL active(CALayer *self, SEL s) { return old_active(self, s) || self.presentationModifiers.count; }

static void (*old_add)(id, SEL, id);

static void more(CALayer *self, SEL s, id m) {
    old_add(self, s, m);
    [[self _context] startTimerIfNeeded];
}

__attribute__((constructor)) static void start(void) {
    Class r = objc_getClass("CARenderer"), c = objc_getClass("CALayer");
    Method m = class_getInstanceMethod(
               r, sel_getUid("_renderLayer:currentTime:parentOpacity:parentFlipped:parentMatrix:frame:clip:")),
           t = class_getInstanceMethod(c, @selector(transform)), o = class_getInstanceMethod(c, @selector(opacity));
    if (!m || !t || !o || !class_getInstanceMethod(c, @selector(_hasAnyAnimations))) return;
    old_transform = (void *)method_setImplementation(t, (IMP)transform);
    old_opacity = (void *)method_setImplementation(o, (IMP)opacity);
    Method h = class_getInstanceMethod(c, sel_getUid("_hasActiveAnimations")),
           n = class_getInstanceMethod(c, sel_getUid("addPresentationModifier:"));
    if (h && n) {
        old_active = (void *)method_setImplementation(h, (IMP)active);
        old_add = (void *)method_setImplementation(n, (IMP)more);
    }
    old_layer = (void *)method_setImplementation(m, (IMP)layer);
#define SETTER(name, sel)                                                         \
    {                                                                             \
        Method q = class_getInstanceMethod(c, sel_getUid(sel));                   \
        if (q) old_##name = (void *)method_setImplementation(q, (IMP)SET_##name); \
    }
#define SET_bounds setBounds
#define SET_position setPosition
#define SET_setOpacity setOpacity
#define SET_animate animate
    SETTER(bounds, "setBounds:")
    SETTER(position, "setPosition:")
    SETTER(setOpacity, "setOpacity:")
    SETTER(animate, "addAnimation:forKey:")
    Method bar = class_getInstanceMethod(objc_getClass("UnifiedField"), sel_getUid("_hideProgressBar:"));
    if (bar) old_showBar = (void *)method_setImplementation(bar, (IMP)showBar);
}
