// The layer of a view does not animate by itself: on a Mac NSView answers actionForLayer:forKey: with "none" unless
// an animation group asks for it. Darling's has no answer, so each move or fade of a view took a quarter of a second:
// a film grew into its place, buttons drifted, text faded in twice. What goes through a view's animator does move
// here, for as long as its group says.
#import "sow.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
static __thread int animator;

@interface NSView (SOWActions)
- (id)actionForLayer:(CALayer *)l forKey:(NSString *)key;
@end

@implementation NSView (SOWActions)

- (id)actionForLayer:(CALayer *)l forKey:(NSString *)key {
    NSAnimationContext *c = nil;
    if (!l.superlayer || (!animator && !(c = [NSAnimationContext currentContext]).allowsImplicitAnimation))
        return [NSNull null];
    if (![@[ @"opacity", @"position" ] containsObject:key]) return [NSNull null];
    double d = (c ?: [NSAnimationContext currentContext]).duration;
    if (d <= 0) return [NSNull null];
    // Where it starts: animations.m
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:key];
    a.duration = d;
    a.timingFunction = [NSAnimationContext currentContext].timingFunction;
    return a;
}

@end

static void (*old_forward)(id, SEL, NSInvocation *);

static void forward(id self, SEL s, NSInvocation *i) {
    animator++;
    @try {
        old_forward(self, s, i);
    } @finally {
        animator--;
    }
}

// A view without drawing of its own leaves its layer's contents to who set them. Darling put an empty picture there
// at each repaint: Safari's background pictures went.
static BOOL own(NSView *v, SEL s) {
    return class_getMethodImplementation(object_getClass(v), s) != class_getMethodImplementation([NSView class], s);
}

static BOOL (*old_drawn)(NSView *, SEL);

static BOOL drawn(NSView *self, SEL s) { return own(self, @selector(drawRect:)) && old_drawn(self, s); }

static void (*old_display)(CALayer *, SEL);

static void display(CALayer *self, SEL s) {
    NSView *v = (id)self.delegate;
    if (![v isKindOfClass:[NSView class]] || v.wantsUpdateLayer || own(v, @selector(drawRect:)) ||
        own(v, @selector(drawLayer:inContext:)) || own(v, @selector(displayLayer:)))
        old_display(self, s);
}

// The overview of the tabs gives its scrolled part a layer that insists on being held at its middle. AppKit goes by
// what the layer says; Darling places every layer by its corner, so the tiles were half a window too far up and to
// the left: nothing to see, or only the last ones in the corner.
static char cornerKey;

static void atCorner(CALayer *l) {
    CGPoint c = [objc_getAssociatedObject(l, &cornerKey) pointValue], a = l.anchorPoint;
    CGSize s = l.bounds.size;
    struct objc_super up = {l, class_getSuperclass(object_getClass(l))};
    ((void (*)(struct objc_super *, SEL, CGPoint))objc_msgSendSuper)(
        &up, @selector(setPosition:), CGPointMake(c.x + a.x * s.width, c.y + a.y * s.height));
}

static void middlePosition(CALayer *l, SEL s, CGPoint p) {
    objc_setAssociatedObject(l, &cornerKey, [NSValue valueWithPoint:p], OBJC_ASSOCIATION_RETAIN);
    atCorner(l);
}

static void middleBounds(CALayer *l, SEL s, CGRect b) {
    struct objc_super up = {l, class_getSuperclass(object_getClass(l))};
    ((void (*)(struct objc_super *, SEL, CGRect))objc_msgSendSuper)(&up, s, b);
    atCorner(l);
}

__attribute__((constructor)) static void start(void) {
    Class middle = objc_getClass("VisualTabPickerClipViewLayer");
    if (middle) {
        class_addMethod(middle, @selector(setPosition:), (IMP)middlePosition, "v@:{CGPoint=dd}");
        class_addMethod(middle, @selector(setBounds:), (IMP)middleBounds, "v@:{CGRect={CGPoint=dd}{CGSize=dd}}");
    }
    Method d = class_getInstanceMethod([NSView class], sel_registerName("_viewDrawingBecomesLayerContents"));
    if (d) old_drawn = (void *)method_setImplementation(d, (IMP)drawn);
    Class backing = objc_getClass("NSViewBackingLayer");
    if (backing) {
        old_display = (void *)class_getMethodImplementation(backing, @selector(display));
        class_replaceMethod(backing, @selector(display), (IMP)display, "v@:");
    }
    Method m = class_getInstanceMethod(objc_getClass("NSAnimatorProxy"), @selector(forwardInvocation:));
    if (m) old_forward = (void *)method_setImplementation(m, (IMP)forward);
}
