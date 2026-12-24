// What Darling draws in the colours of the light look only: fields for searching, the heads of tables, bars for
// scrolling. When things are light its own drawing stays. NSGraphicsStyle is where it draws them (see also
// controlslook.m).
#import "sow.h"
BOOL SOWDark(void); // controlslook.m

static void fill(NSRect r, CGFloat white) {
    [[NSColor colorWithCalibratedWhite:white alpha:1] setFill];
    NSRectFill(r);
}

static NSColor *white(CGFloat strength) { return [NSColor colorWithCalibratedWhite:1 alpha:strength]; }

// white in the light; it changes with the look, also under what is being typed
static NSColor *plate(NSString *name, CGFloat dark) {
    return [NSColor colorWithName:name
                  dynamicProvider:^NSColor *(NSAppearance *a) {
                      return [NSColor colorWithCalibratedWhite:[[a bestMatchFromAppearancesWithNames:@[
                                          NSAppearanceNameAqua, NSAppearanceNameDarkAqua
                                      ]] isEqual:NSAppearanceNameDarkAqua]
                                                                   ? dark
                                                                   : 1
                                                         alpha:1];
                  }];
}

NSColor *SOWSearchPlate(void) {
    static NSColor *c;
    if (!c) c = [plate(@"SOWSearchPlate", 0.22) retain];
    return c;
}

// The address field's (look.m)
NSColor *SOWFieldPlate(void) {
    static NSColor *c;
    if (!c) c = [plate(@"SOWFieldPlate", 0.24) retain];
    return c;
}

static void (*old_field)(id, SEL, NSRect, CGFloat, BOOL);
static BOOL searching;
static void (*old_cell)(NSTextFieldCell *, SEL, NSRect, NSView *);

static void cell(NSTextFieldCell *self, SEL s, NSRect r, NSView *v) {
    BOOL was = searching;
    searching = [self isKindOfClass:[NSSearchFieldCell class]];
    old_cell(self, s, r, v);
    searching = was;
}

// Those for searching are round at both ends, as since macOS 26
static void field(id self, SEL s, NSRect r, CGFloat radius, BOOL enabled) {
    r = NSInsetRect(r, 0.5, 0.5);
    radius = searching ? MAX(radius, NSHeight(r) / 2) : 6;
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
    [SOWSearchPlate() setFill];
    [p fill];
    [SOWDark() ? white(enabled ? 0.16 : 0.08) : [NSColor colorWithCalibratedWhite:0 alpha:enabled ? 0.17 : 0.09]
        setStroke];
    p.lineWidth = 1;
    [p stroke];
}

static void (*old_glass)(id, SEL, NSRect, NSControlSize), (*old_cancel)(id, SEL, NSRect, NSControlSize);

// Darling's black lines, in white
static void turned(id self, SEL s, NSRect r, NSControlSize z, void (*draw)(id, SEL, NSRect, NSControlSize)) {
    CGContextRef c = [NSGraphicsContext currentContext].graphicsPort;
    CGContextSaveGState(c);
    CGContextBeginTransparencyLayer(c, NULL);
    draw(self, s, r, z);
    [white(1) set];
    NSRectFillUsingOperation(NSInsetRect(r, -4, -4), NSCompositingOperationSourceIn);
    CGContextEndTransparencyLayer(c);
    CGContextRestoreGState(c);
}

static void glass(id self, SEL s, NSRect r, NSControlSize z) {
    if (SOWDark())
        turned(self, s, r, z, old_glass);
    else
        old_glass(self, s, r, z);
}

static void cancel(id self, SEL s, NSRect r, NSControlSize z) {
    if (!SOWDark()) return old_cancel(self, s, r, z);
    CGFloat d = MIN(z == NSControlSizeSmall  ? 11
                    : z == NSControlSizeMini ? 9
                                             : 14,
                    MIN(NSWidth(r), NSHeight(r))),
            k = d * 3 / 14, x = NSMidX(r), y = NSMidY(r);
    [white(0.55) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x - d / 2, y - d / 2, d, d)] fill];
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(x - k, y - k)];
    [p lineToPoint:NSMakePoint(x + k, y + k)];
    [p moveToPoint:NSMakePoint(x - k, y + k)];
    [p lineToPoint:NSMakePoint(x + k, y - k)];
    [SOWSearchPlate() setStroke];
    p.lineWidth = MAX(1, 1.25 * d / 14);
    [p stroke];
}

static void (*old_head)(id, SEL, NSRect, BOOL), (*old_corner)(id, SEL, NSRect);

static void band(NSRect r, CGFloat w) {
    fill(r, w);
    fill(NSMakeRect(NSMinX(r), NSMinY(r), NSWidth(r), 1), 0.24);
    fill(NSMakeRect(NSMinX(r), NSMaxY(r) - 1, NSWidth(r), 1), 0.24);
}

static void head(id self, SEL s, NSRect r, BOOL chosen) {
    if (!SOWDark()) return old_head(self, s, r, chosen);
    band(r, chosen ? 0.27 : 0.16);
    if (!chosen && NSHeight(r) > 8 && NSWidth(r) >= 1)
        fill(NSMakeRect(NSMaxX(r) - 1, NSMinY(r) + 3, 1, NSHeight(r) - 6), 0.27);
}

static void corner(id self, SEL s, NSRect r) {
    if (SOWDark())
        band(r, 0.16);
    else
        old_corner(self, s, r);
}

static void (*old_track)(id, SEL, NSRect, BOOL, BOOL), (*old_knob)(id, SEL, NSRect, BOOL, BOOL),
    (*old_between)(id, SEL, NSRect, BOOL);

static void track(id self, SEL s, NSRect r, BOOL upright, BOOL first) {
    if (!SOWDark()) return old_track(self, s, r, upright, first);
    fill(r, 0.17);
    fill(upright ? NSMakeRect(NSMinX(r), NSMinY(r), 1, NSHeight(r)) : NSMakeRect(NSMinX(r), NSMinY(r), NSWidth(r), 1),
         0.24);
}

static void knob(id self, SEL s, NSRect r, BOOL upright, BOOL pressed) {
    if (!SOWDark()) return old_knob(self, s, r, upright, pressed);
    CGFloat thick = upright ? NSWidth(r) : NSHeight(r), across = thick >= 15 ? 8 : 6,
            in = floor((thick - across) / 2) + 1;
    if (thick < across + 2) return;
    NSRect k = upright ? NSMakeRect(NSMinX(r) + in, NSMinY(r) + 1, across, NSHeight(r) - 2)
                       : NSMakeRect(NSMinX(r) + 1, NSMinY(r) + in, NSWidth(r) - 2, across);
    if (NSWidth(k) < 1 || NSHeight(k) < 1) return;
    CGFloat round = MIN(NSWidth(k), NSHeight(k)) / 2;
    [[NSColor colorWithCalibratedWhite:pressed ? 0.55 : 0.42 alpha:1] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:k xRadius:round yRadius:round] fill];
}

static void between(id self, SEL s, NSRect r, BOOL flipped) {
    if (SOWDark())
        fill(r, 0.17);
    else
        old_between(self, s, r, flipped);
}

__attribute__((constructor)) static void begin(void) {
#define SWAP(name, f)                                                  \
    do {                                                               \
        Method m = class_getInstanceMethod(c, sel_registerName(name)); \
        if (m)                                                         \
            *(IMP *)&old_##f = method_setImplementation(m, (IMP)f);    \
        else                                                           \
            fprintf(stderr, "[compat] no %s\n", name);                 \
    } while (0)
    {
        Method m = class_getInstanceMethod([NSTextFieldCell class], @selector(drawWithFrame:inView:));
        if (m) old_cell = (void *)method_setImplementation(m, (IMP)cell);
    }
    Class c = objc_getClass("NSGraphicsStyle");
    SWAP("drawRoundedTextFieldBezelInRect:radius:enabled:", field);
    SWAP("drawSearchGlyphInRect:controlSize:", glass);
    SWAP("drawSearchCancelGlyphInRect:controlSize:", cancel);
    SWAP("drawTableViewHeaderInRect:highlighted:", head);
    SWAP("drawTableViewCornerInRect:", corner);
    SWAP("drawScrollerTrackInRect:vertical:upOrLeft:", track);
    SWAP("drawScrollerKnobInRect:vertical:highlight:", knob);
    SWAP("drawScrollerCornerInRect:flipped:", between);
}
