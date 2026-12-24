// NSOcclusionDetectionView: Safari lets some settings (feature flags, extensions, developer options) change only
// while no window of another program covers them, so that a click can't be meant for something else. The view tells
// when it is covered and when it is free.
#import "sow.h"
extern NSString *const NSOcclusionDetectionViewDidBecomeOccludedNotification,
    *const NSOcclusionDetectionViewDidBecomeUnoccludedNotification;

@interface NSView (Occlusion)
- (void)sowCheckOcclusion;
@end

static char timerKey, stateKey, countKey; // the state is nil before the first check

static BOOL covered(NSView *v) {
    NSWindow *w = v.window;
    if (!w.isVisible) return YES;
    // The list counts from the top
    NSRect r = [w convertRectToScreen:[v convertRect:v.bounds toView:nil]];
    r.origin.y = NSMaxY([NSScreen screens][0].frame) - NSMaxY(r);
    NSArray *above = [(NSArray *)CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenAboveWindow,
                                                            (CGWindowID)w.windowNumber) autorelease];
    for (NSDictionary *i in above) {
        CGRect other;
        if ([i[(id)kCGWindowOwnerPID] intValue] == getpid() ||
            !CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)i[(id)kCGWindowBounds], &other))
            continue;
        if (i[(id)kCGWindowAlpha] && [i[(id)kCGWindowAlpha] doubleValue] <= 0) continue;
        if (NSIntersectsRect(r, NSRectFromCGRect(other))) return YES;
    }
    return NO;
}

static void look(NSView *self, SEL s) {
    if (!self.window) return;
    BOOL now = covered(self);
    NSNumber *was = objc_getAssociatedObject(self, &stateKey);
    if (was && was.boolValue == now) return;
    objc_setAssociatedObject(self, &stateKey, @(now), OBJC_ASSOCIATION_RETAIN);
    if (now) {
        objc_setAssociatedObject(self, &countKey, @([objc_getAssociatedObject(self, &countKey) intValue] + 1),
                                 OBJC_ASSOCIATION_RETAIN);
    }
    [[NSNotificationCenter defaultCenter]
        postNotificationName:now ? NSOcclusionDetectionViewDidBecomeOccludedNotification
                                 : NSOcclusionDetectionViewDidBecomeUnoccludedNotification
                      object:self];
}

static void moved(NSView *self, SEL s) {
    [objc_getAssociatedObject(self, &timerKey) invalidate];
    objc_setAssociatedObject(self, &timerKey, nil, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(self, &stateKey, nil, OBJC_ASSOCIATION_RETAIN);
    if (!self.window) return;
    // Nothing tells when windows of other programs move.
    __block NSView *view = self;
    NSTimer *t = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { [view sowCheckOcclusion]; }];
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    objc_setAssociatedObject(self, &timerKey, t, OBJC_ASSOCIATION_RETAIN);
    [self performSelector:@selector(sowCheckOcclusion) withObject:nil afterDelay:0];
}

// The number of times it has been covered is the token: it stays valid until that happens again.
static id validate(NSView *self, SEL s, id token) {
    look(self, s);
    id now = @([objc_getAssociatedObject(self, &countKey) intValue] + 1);
    return [objc_getAssociatedObject(self, &stateKey) boolValue] || (token && ![token isEqual:now]) ? nil : now;
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("NSOcclusionDetectionView");
    if (!c) return;
    class_addMethod(c, @selector(sowCheckOcclusion), (IMP)look, "v@:");
    class_addMethod(c, @selector(viewDidMoveToWindow), (IMP)moved, "v@:");
    class_addMethod(c, sel_registerName("validateNoOcclusionSinceToken:"), (IMP)validate, "@@:@");
}
