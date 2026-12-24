// Glass (NSGlassEffectView of macOS 26), without a blur.
#import "look.h"

@interface NSGlassEffectView (Private)
@property NSInteger _variant, _subvariant, _interactionState;
@end

// Glass: a plate like the toolbar's. There is no blur; what is behind it is one colour in most places.
static void drawGlass(NSView *self, SEL s, NSRect dirty) {
    NSGlassEffectView *g = (id)self;
    NSRect r = self.bounds;
    CGFloat round = MIN(g.cornerRadius, MIN(NSWidth(r), NSHeight(r)) / 2);
    BOOL night = dark(self);
    // A tab that is not the active one
    if (g._variant == 13) {
        [[NSColor colorWithCalibratedWhite:night ? 1 : 0 alpha:0.05] set];
        [[NSBezierPath bezierPathWithRoundedRect:r xRadius:round yRadius:round] fill];
        return;
    }
    [g.tintColor ?: [NSColor colorWithCalibratedWhite:night ? 0.3 : 1 alpha:0.9] set];
    [[NSBezierPath bezierPathWithRoundedRect:r xRadius:round yRadius:round] fill];
    [[NSColor colorWithCalibratedWhite:night ? 1 : 0 alpha:0.08] set];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 0.5, 0.5)
                                     xRadius:MAX(round - 0.5, 0)
                                     yRadius:MAX(round - 0.5, 0)] stroke];
}

@implementation NSGlassEffectView (Private)
SOW_VALUE(NSInteger, _subvariant, set_subvariant, 0)
SOW_VALUE(NSInteger, _interactionState, set_interactionState, 0)

- (NSInteger)_variant {
    return [objc_getAssociatedObject(self, @selector(_variant)) integerValue];
}

- (void)set_variant:(NSInteger)v {
    objc_setAssociatedObject(self, @selector(_variant), @(v), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self setNeedsDisplay:YES];
    if (getenv("SOW_LOG"))
        fprintf(stderr, "[glass] variant %ld in %s\n", (long)v, object_getClassName(self.superview.superview));
}

@end

// What is on the glass is as large as the glass.
static void (*old_glassContent)(NSView *, SEL, NSView *);

static void glassContent(NSView *self, SEL s, NSView *v) {
    old_glassContent(self, s, v);
    if (v.superview != self) return;
    if (v.translatesAutoresizingMaskIntoConstraints) {
        v.frame = self.bounds;
        v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        return;
    }
    [NSLayoutConstraint activateConstraints:@[
        [v.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [v.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [v.topAnchor constraintEqualToAnchor:self.topAnchor], [v.bottomAnchor constraintEqualToAnchor:self.bottomAnchor]
    ]];
}

static void (*old_glassRadius)(NSView *, SEL, CGFloat);

static void glassRadius(NSView *self, SEL s, CGFloat r) {
    old_glassRadius(self, s, r);
    [self setNeedsDisplay:YES];
}

static void (*old_glassTint)(NSView *, SEL, id);

static void glassTint(NSView *self, SEL s, id c) {
    old_glassTint(self, s, c);
    [self setNeedsDisplay:YES];
}

void SOWInstallGlass(void) {
    class_addMethod(objc_getClass("NSGlassEffectView"), @selector(drawRect:), (IMP)drawGlass,
                    "v48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16");
    REPLACE("NSGlassEffectView", "setContentView:", glassContent);
    REPLACE("NSGlassEffectView", "setCornerRadius:", glassRadius);
    REPLACE("NSGlassEffectView", "setTintColor:", glassTint);
}
