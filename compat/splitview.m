// Split view items keep the limits they are given, also when they come back from being collapsed, and can have views
// at their top edge (macOS 26).
#import "sow.h"
#import <AppKit/NSLayoutGuide.h>
#import <AppKit/NSLayoutAnchor.h>
#import <QuartzCore/QuartzCore.h>

static char kLimits, kTop;

static void limit(NSSplitViewItem *i, NSView *host) {
    if (!host) return;
    NSArray *k = objc_getAssociatedObject(host, &kLimits);
    if (!k) {
        k = @[
            [host.widthAnchor constraintGreaterThanOrEqualToConstant:0],
            [host.widthAnchor constraintLessThanOrEqualToConstant:0]
        ];
        // Stronger than the item's hold on its length, weaker than the window's size
        for (NSLayoutConstraint *c in k)
            c.priority = 510;
        objc_setAssociatedObject(host, &kLimits, k, OBJC_ASSOCIATION_RETAIN);
    }
    CGFloat v[2] = {i.minimumThickness, i.maximumThickness};
    for (int n = 0; n < 2; n++) {
        NSLayoutConstraint *c = k[n];
        if (v[n] >= 0 && c.constant != v[n]) c.constant = v[n];
        if (c.active != (v[n] >= 0 && !i.collapsed)) c.active = !c.active;
    }
}

@interface NSSplitViewItem (Host)
- (NSView *)_existingHostView;
@end
static NSView *(*old_hostView)(NSSplitViewItem *, SEL);

static NSView *hostView(NSSplitViewItem *self, SEL s) {
    NSView *v = old_hostView(self, s);
    limit(self, v);
    return v;
}

static void (*old_setMin)(NSSplitViewItem *, SEL, CGFloat);

static void setMin(NSSplitViewItem *self, SEL s, CGFloat v) {
    old_setMin(self, s, v);
    limit(self, self._existingHostView);
}

static void (*old_setMax)(NSSplitViewItem *, SEL, CGFloat);

static void setMax(NSSplitViewItem *self, SEL s, CGFloat v) {
    old_setMax(self, s, v);
    limit(self, self._existingHostView);
}

static void (*old_hid)(NSSplitViewItem *, SEL, BOOL);

static void hid(NSSplitViewItem *self, SEL s, BOOL v) {
    old_hid(self, s, v);
    limit(self, self._existingHostView);
}

// AppKit tells the controller before, while and after an item opens or closes; Safari takes away the picture it lays
// over the page meanwhile only when it hears of the end.
@interface NSSplitViewController (SOWChanges)
- (void)splitViewItem:(NSSplitViewItem *)i willChangeCollapsed:(BOOL)c animated:(BOOL)a;
- (void)splitViewItem:(NSSplitViewItem *)i isChangingCollapsed:(BOOL)c animated:(BOOL)a;
- (void)splitViewItem:(NSSplitViewItem *)i didChangeCollapsed:(BOOL)c animated:(BOOL)a;
@end

@implementation NSSplitViewController (SOWChanges)

- (void)splitViewItem:(NSSplitViewItem *)i willChangeCollapsed:(BOOL)c animated:(BOOL)a {
}

- (void)splitViewItem:(NSSplitViewItem *)i isChangingCollapsed:(BOOL)c animated:(BOOL)a {
}

- (void)splitViewItem:(NSSplitViewItem *)i didChangeCollapsed:(BOOL)c animated:(BOOL)a {
}

@end

// waiting.m
static char kAnimated;
extern void SOWHoldWindows(BOOL hold);

// The movement: Darling puts the item in its new state at once. That state is laid out, and the layers slide there
// from where they were.
static CGPoint place(NSView *v) { return v.layer ? v.layer.position : CGPointZero; }

static void slide(NSView *v, CGPoint from) {
    CALayer *l = v.layer;
    CGPoint to = l.position;
    [l removeAnimationForKey:@"position"];
    if (!l || CGPointEqualToPoint(from, to)) return;
    // To where the layer is by then
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"position"];
    a.fromValue = [NSValue valueWithPoint:from];
    a.duration = 0.25;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [l addAnimation:a forKey:@"position"];
}

static id (*old_animator)(NSSplitViewItem *, SEL);

static id animator(NSSplitViewItem *self, SEL s) {
    objc_setAssociatedObject(self, &kAnimated, @YES, OBJC_ASSOCIATION_RETAIN);
    return old_animator(self, s);
}

extern NSArray *SOWTitles(NSSplitViewItem *); // titlebar.m
static void (*old_setCollapsed)(NSSplitViewItem *, SEL, BOOL);

static void setCollapsed(NSSplitViewItem *self, SEL s, BOOL v) {
    BOOL animated = objc_getAssociatedObject(self, &kAnimated) != nil;
    objc_setAssociatedObject(self, &kAnimated, nil, OBJC_ASSOCIATION_RETAIN);
    NSSplitView *view = (id)self._existingHostView.superview;
    NSSplitViewController *c = [view isKindOfClass:[NSSplitView class]] ? (id)view.delegate : nil;
    if (self.collapsed == v || ![c isKindOfClass:[NSSplitViewController class]]) {
        old_setCollapsed(self, s, v);
        return;
    }
    [c splitViewItem:self willChangeCollapsed:v animated:animated];
    NSArray *views = animated ? [[view.subviews copy] autorelease] : nil;
    NSMutableArray *from = [NSMutableArray array];
    for (NSView *w in views)
        [from addObject:[NSValue valueWithPoint:place(w)]];
    NSView *own = self._existingHostView;
    old_setCollapsed(self, s, v);
    [c splitViewItem:self isChangingCollapsed:v animated:animated];
    if (!animated) {
        [view.window layoutIfNeeded];
        [c splitViewItem:self didChangeCollapsed:v animated:NO];
        return;
    }
    void (^move)(void) = ^{
        for (NSUInteger i = 0; i < views.count; i++) {
            if (![views[i] isHidden]) {
                // What opens comes from its side of the window
                NSView *w = views[i];
                CGPoint p = [from[i] pointValue];
                if (w == own && !v) p = CGPointMake(place(w).x + (i ? 1 : -1) * w.bounds.size.width, place(w).y);
                slide(w, p);
                if (w == own && !v) {
                    for (NSView *t in SOWTitles(self))
                        slide(t, CGPointMake(place(t).x + p.x - place(w).x, place(t).y));
                }
            }
        }
    };
    // Only in the block Safari gives its sidebar the width it had: no layout and no picture of the whole window
    // before that.
    SOWHoldWindows(YES);
    dispatch_async(dispatch_get_main_queue(), ^{
        [c splitViewItem:self didChangeCollapsed:v animated:YES];
        [view.window layoutIfNeeded];
        move();
        SOWHoldWindows(NO);
    });
}

__attribute__((constructor)) static void install(void) {
    REPLACE("NSSplitViewItem", "_hostView", hostView);
    REPLACE("NSSplitViewItem", "animator", animator);
    REPLACE("NSSplitViewItem", "setCollapsed:", setCollapsed);
    REPLACE("NSSplitViewItem", "setMinimumThickness:", setMin);
    REPLACE("NSSplitViewItem", "setMaximumThickness:", setMax);
    REPLACE("NSSplitViewItem", "_hostViewDidSetHidden:", hid);
}
