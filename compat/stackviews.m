// Views that only arrange others (stack and grid views): where their first line of text is, and controls that stick
// out of them.
#import "sow.h"

@interface NSView (Arranging)
- (NSRect)calculateVisibleRect;
@end

static CGFloat heightOf(NSView *v) {
    CGFloat h = v.intrinsicContentSize.height;
    return h > 0 ? h : NSHeight([v alignmentRectForFrame:v.frame]);
}

// The first line is that of the first view, or in a row that of the view where it is lowest, so a label beside the
// stack view is level with it.
static CGFloat baseline(NSStackView *self, BOOL first) {
    CGFloat result = 0, row = 0;
    NSMutableArray *views = [NSMutableArray array];
    for (NSView *v in self.arrangedSubviews) {
        if (!v.hidden) {
            [views addObject:v];
            row = MAX(row, heightOf(v));
        }
    }
    NSEdgeInsets e = self.edgeInsets;
    if (!views.count) return 0;
    if (self.orientation == NSUserInterfaceLayoutOrientationVertical) {
        return first ? e.top + [views[0] firstBaselineOffsetFromTop]
                     : e.bottom + [views.lastObject lastBaselineOffsetFromBottom];
    }
    NSLayoutAttribute a = self.alignment;
    for (NSView *v in views) {
        CGFloat room = a == NSLayoutAttributeCenterY                                   ? (row - heightOf(v)) / 2
                       : a == (first ? NSLayoutAttributeBottom : NSLayoutAttributeTop) ? row - heightOf(v)
                                                                                       : 0;
        result = MAX(result, room + (first ? v.firstBaselineOffsetFromTop : v.lastBaselineOffsetFromBottom));
    }
    return result + (first ? e.top : e.bottom);
}

@implementation NSStackView (Baseline)

- (CGFloat)firstBaselineOffsetFromTop {
    return baseline(self, YES);
}

- (CGFloat)lastBaselineOffsetFromBottom {
    return baseline(self, NO);
}

@end

// The frame of a button or pop-up button is a little larger than what is lined up, and views don't clip on macOS: its
// edge shows outside too.
static NSRect (*old_visible)(NSView *, SEL);

static NSRect visible(NSView *self, SEL s) {
    NSRect r = old_visible(self, s);
    static Class grid;
    if (!grid) grid = objc_getClass("NSGridView");
    if (NSIsEmptyRect(r) || self.layer || !self.superview ||
        !([self isKindOfClass:grid] || [self isKindOfClass:[NSStackView class]]))
        return r;
    return NSIntersectionRect([self convertRect:self.superview.visibleRect fromView:self.superview],
                              NSInsetRect(self.bounds, -4, -4));
}

// A stack view holds a label at the height it asks for. One that wraps at the width it was given asks for one line
// only, and lost the others.
@interface NSTextField (Wrapping)
- (BOOL)_wrapsAtLayoutWidth;
@end
static NSSize (*old_labelSize)(NSTextField *, SEL);

static NSSize labelSize(NSTextField *self, SEL s) {
    NSSize z = old_labelSize(self, s);
    CGFloat w = NSWidth(self.frame);
    if (self.editable || w <= 0 || w >= z.width || ![self.superview isKindOfClass:[NSStackView class]] ||
        ![self _wrapsAtLayoutWidth])
        return z;
    z.height = MAX(z.height, [self.cell cellSizeForBounds:NSMakeRect(0, 0, w, 1e5)].height);
    return z;
}

// A column inside a row that lines up middles is as high as what it holds. Darling wants that exactly as much as it
// wants the column to fill the row, and chose the second: the names in the list of downloads were at the top of their
// rows, not beside their icons. One that says it wants that more (the rows of the page menu) got no more for it.
static void (*old_moved)(NSView *, SEL);
static char low;

static void moved(NSStackView *self, SEL s) {
    old_moved(self, s);
    NSStackView *row = (id)self.superview;
    if (!self.window || self.orientation != NSUserInterfaceLayoutOrientationVertical ||
        ![row isKindOfClass:[NSStackView class]] || objc_getAssociatedObject(self, &low))
        return;
    if (row.orientation != NSUserInterfaceLayoutOrientationHorizontal || row.alignment != NSLayoutAttributeCenterY)
        return;
    CGFloat hug = [self huggingPriorityForOrientation:NSLayoutConstraintOrientationVertical];
    if (hug < 250) return;
    NSLayoutConstraint *c = [self.heightAnchor constraintEqualToConstant:0];
    c.priority = hug > 250 ? 250.3 : 249.7;
    c.active = YES;
    objc_setAssociatedObject(self, &low, c, OBJC_ASSOCIATION_RETAIN);
}

// Safari measures some boxes of its start page before it shows them. How many lines a text needs is known only once
// it has its width, and AppKit lays out again after that; here the box about private browsing was a line too low. So
// the box is laid out as high as it was measured, and grows while a text lacks room. Every new tab asks for the same
// boxes: what came out for the same texts at the same width is kept.
static void contents(NSView *v, NSMutableString *all) {
    if (v.hidden) return;
    [all appendFormat:@"%s", object_getClassName(v)];
    if ([v isKindOfClass:[NSTextField class]])
        [all appendFormat:@"“%@” %g", [(NSTextField *)v stringValue], [(NSTextField *)v font].pointSize];
    for (NSView *x in v.subviews)
        contents(x, all);
}

static CGFloat lacking(NSView *v) {
    CGFloat most = 0;
    if ([v isKindOfClass:[NSTextField class]] && !v.hidden && v.frame.size.width > 0 &&
        [(NSTextField *)v _wrapsAtLayoutWidth])
        most = v.intrinsicContentSize.height - v.frame.size.height;
    for (NSView *x in v.subviews)
        most = MAX(most, lacking(x));
    return most;
}

static double (*old_height)(NSView *, SEL, double, id);

static double height(NSView *self, SEL s, double w, id b) {
    double h = old_height(self, s, w, b);
    NSRect was = self.frame;
    static NSMutableDictionary *kept;
    if (!kept) kept = [NSMutableDictionary new];
    NSMutableString *k = [NSMutableString stringWithFormat:@"%g %g ", w, h];
    contents(self, k);
    NSNumber *n = [NSThread isMainThread] ? kept[k] : nil;
    if (n) return n.doubleValue;
    for (int i = 0; i < 12; i++) {
        [self setFrameSize:NSMakeSize(w, h)];
        [self layoutSubtreeIfNeeded];
        CGFloat more = lacking(self);
        if (more < 0.5) break;
        h += ceil(more);
    }
    self.frame = was;
    if ([NSThread isMainThread]) {
        if (kept.count > 200) [kept removeAllObjects];
        kept[k] = @(h);
    }
    return h;
}

// A stack view leaves out what is hidden, unless told otherwise (macOS since 10.11).
static id (*old_initStack)(NSStackView *, SEL, NSRect);

static id initStack(NSStackView *self, SEL s, NSRect f) {
    self = old_initStack(self, s, f);
    self.detachesHiddenViews = YES;
    return self;
}

// Constraints place a stack view made from its views, and what is in a stack view.
static id (*old_stackWith)(id, SEL, NSArray *);

static id stackWith(id self, SEL s, NSArray *views) {
    NSStackView *v = old_stackWith(self, s, views);
    v.translatesAutoresizingMaskIntoConstraints = NO;
    for (NSView *a in views)
        a.translatesAutoresizingMaskIntoConstraints = NO;
    return v;
}

static void (*old_arrange)(NSStackView *, SEL, NSView *, NSInteger);

static void arrange(NSStackView *self, SEL s, NSView *v, NSInteger i) {
    v.translatesAutoresizingMaskIntoConstraints = NO;
    old_arrange(self, s, v, i);
}

static void (*old_arrangeLast)(NSStackView *, SEL, NSView *);

static void arrangeLast(NSStackView *self, SEL s, NSView *v) {
    v.translatesAutoresizingMaskIntoConstraints = NO;
    old_arrangeLast(self, s, v);
}

__attribute__((constructor)) static void install(void) {
    {
        Method h =
            class_getInstanceMethod([NSView class], sel_registerName("safari_viewHeightForViewWidth:usingSetUpBlock:"));
        if (h && [NSTextField instancesRespondToSelector:@selector(_wrapsAtLayoutWidth)])
            old_height = (void *)method_setImplementation(h, (IMP)height);
    }
    {
        Method d = class_getInstanceMethod([NSStackView class], @selector(viewDidMoveToWindow));
        old_moved = (void *)method_getImplementation(d);
        class_replaceMethod([NSStackView class], @selector(viewDidMoveToWindow), (IMP)moved, "v@:");
    }
    if ([NSTextField instancesRespondToSelector:@selector(_wrapsAtLayoutWidth)]) {
        old_labelSize = (void *)method_setImplementation(
            class_getInstanceMethod([NSTextField class], @selector(intrinsicContentSize)), (IMP)labelSize);
    }
    Method m = class_getInstanceMethod([NSView class], @selector(calculateVisibleRect));
    if (m) old_visible = (void *)method_setImplementation(m, (IMP)visible);
    Method made = class_getClassMethod([NSStackView class], @selector(stackViewWithViews:));
    if (made) old_stackWith = (void *)method_setImplementation(made, (IMP)stackWith);
    REPLACE("NSStackView", "insertArrangedSubview:atIndex:", arrange);
    REPLACE("NSStackView", "addArrangedSubview:", arrangeLast);
    REPLACE("NSStackView", "initWithFrame:", initStack);
}
