// A plain view's background colour. AppKit has it as a private property that puts the colour on the view's layer;
// Darling's keeps it and shows nothing, so the "Show Reader" button of the page menu was white text on white. Views
// that draw a background themselves (fields, lists, scroll views) have methods of their own and don't come here.
#import "sow.h"
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>

static char given; // a colour of ours is on the layer

static NSColor *colorOf(NSView *v) { return [(id)v backgroundColor]; }

static void paint(NSView *v) {
    CALayer *l = v.layer;
    if (!l) return;
    NSColor *c = colorOf(v);
    if (!c && !objc_getAssociatedObject(v, &given)) return;
    // As light or dark as the view is
    NSAppearance *before = [[NSAppearance currentAppearance] retain];
    [NSAppearance setCurrentAppearance:v.effectiveAppearance];
    CGColorRef g = c.CGColor;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    l.backgroundColor = g;
    if (v.superview.layer.cornerRadius && !l.cornerRadius) l.cornerRadius = v.superview.layer.cornerRadius;
    [CATransaction commit];
    [NSAppearance setCurrentAppearance:before];
    [before release];
    objc_setAssociatedObject(v, &given, c ? @YES : nil, OBJC_ASSOCIATION_RETAIN);
}

// The button, or the row in it that fills it: that one gets the colour, and the button's round corners
static BOOL plain(NSView *v) {
    static Class c;
    if (!c) c = objc_getClass("AssistantPopoverResultCollectionViewCellActionButton");
    return c && ([v isKindOfClass:c] || [v.superview isKindOfClass:c]);
}

static void (*old_color)(NSView *, SEL, NSColor *);

static void color(NSView *self, SEL s, NSColor *c) {
    old_color(self, s, c);
    if (plain(self)) paint(self);
}

// The layer may have come later than the colour
static void (*old_window)(NSView *, SEL, id);

static void window(NSView *self, SEL s, id w) {
    old_window(self, s, w);
    if (w && colorOf(self) && plain(self)) paint(self);
}

static void (*old_changed)(NSView *, SEL);

static void changed(NSView *self, SEL s) {
    old_changed(self, s);
    if (colorOf(self) && plain(self)) paint(self);
}

__attribute__((constructor)) static void start(void) {
    if (!objc_getClass("BrowserWindow")) return;
#define H(sel, f)                                                                  \
    do {                                                                           \
        Method m = class_getInstanceMethod([NSView class], sel_registerName(sel)); \
        if (m)                                                                     \
            old_##f = (void *)method_setImplementation(m, (IMP)f);                 \
        else                                                                       \
            fprintf(stderr, "[compat] no -[NSView %s]\n", sel);                    \
    } while (0)
    H("setBackgroundColor:", color);
    H("_setWindow:", window);
    H("viewDidChangeEffectiveAppearance", changed);
}
