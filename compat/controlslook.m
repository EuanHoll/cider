// The controls as macOS 26 draws them: flat, light grey, without outlines, blue where something is on. Darling's are
// those of macOS 10.14, and in a window that is not the front one, such as a popover, it left out the blue.
// NSGraphicsStyle is where Darling draws them. Also the panel of a popover.
#import "sow.h"
#import <dlfcn.h>

static BOOL dark(void) {
    NSAppearance *a = [NSAppearance currentAppearance] ?: NSApp.effectiveAppearance;
    return [[a bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]]
        isEqual:NSAppearanceNameDarkAqua];
}

BOOL SOWDark(void) { return dark(); }

// Black over light, white over dark
static NSColor *ink(CGFloat strength) { return [NSColor colorWithCalibratedWhite:dark() ? 1 : 0 alpha:strength]; }

static NSColor *blue(BOOL pressed) {
    return pressed ? [NSColor colorWithDeviceRed:0 green:0.44 blue:0.87 alpha:1]
                   : [NSColor colorWithDeviceRed:0 green:0.533 blue:1 alpha:1];
}

static NSBezierPath *rounded(NSRect r, CGFloat radius) {
    radius = MIN(radius, MIN(NSWidth(r), NSHeight(r)) / 2);
    return [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
}

static void line(const CGFloat (*p)[2], int n, CGFloat width, NSColor *c) {
    NSBezierPath *l = [NSBezierPath bezierPath];
    for (int i = 0; i < n; i++) {
        if (i)
            [l lineToPoint:NSMakePoint(p[i][0], p[i][1])];
        else
            [l moveToPoint:NSMakePoint(p[i][0], p[i][1])];
    }
    l.lineWidth = width;
    l.lineCapStyle = NSRoundLineCapStyle;
    l.lineJoinStyle = NSRoundLineJoinStyle;
    [c setStroke];
    [l stroke];
}

@interface NSObject (SOWStyle)
- (NSBezierPath *)toggleBoxPathInRect:(NSRect)r radio:(BOOL)radio controlSize:(NSControlSize)size;
@end

static void toggle(id style, NSRect r, BOOL radio, NSInteger state, BOOL pressed, BOOL enabled, NSControlSize size) {
    NSRect b = [style toggleBoxPathInRect:r radio:radio controlSize:size].bounds;
    b.origin.x = round(NSMinX(b));
    b.origin.y = round(NSMinY(b));
    CGFloat w = NSWidth(b), radius = radio ? w / 2 : w * 0.29, x = NSMinX(b), y = NSMinY(b);
    NSBezierPath *box = rounded(b, radius);
    CGContextRef c = [[NSGraphicsContext currentContext] graphicsPort];
    CGContextSaveGState(c);
    BOOL on = state != NSOffState, colour = on;
    if (colour) {
        [[blue(pressed) colorWithAlphaComponent:enabled ? 1 : 0.4] setFill];
        [box fill];
    } else {
        [ink((on ? 0.13 : 0.09) + (pressed ? 0.08 : 0)) setFill];
        [box fill];
        if (!on) {
            NSBezierPath *edge = rounded(NSInsetRect(b, 0.5, 0.5), radius - 0.5);
            [ink(enabled ? 0.12 : 0.06) setStroke];
            [edge stroke];
        }
    }
    NSColor *mark = colour ? [NSColor colorWithCalibratedWhite:1 alpha:enabled ? 1 : 0.8] : ink(enabled ? 0.8 : 0.3);
    if (state == NSMixedState) {
        line((CGFloat[][2]){{x + w * 0.28, y + w / 2}, {x + w * 0.72, y + w / 2}}, 2, w * 0.13, mark);
    } else if (on && radio) {
        CGFloat d = w * 0.38;
        [mark setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMidX(b) - d / 2, NSMidY(b) - d / 2, d, d)] fill];
    } else if (on) {
        line((CGFloat[][2]){{x + w * 0.27, y + w * 0.48}, {x + w * 0.44, y + w * 0.29}, {x + w * 0.74, y + w * 0.72}},
             3, w * 0.13, mark);
    }
    CGContextRestoreGState(c);
}

static void checkBox(id self, SEL s, NSRect r, NSInteger state, BOOL pressed, BOOL enabled, BOOL active,
                     NSControlSize size) {
    toggle(self, r, NO, state, pressed, enabled, size);
}

static void radioButton(id self, SEL s, NSRect r, NSInteger state, BOOL pressed, BOOL enabled, BOOL active,
                        NSControlSize size) {
    toggle(self, r, YES, state, pressed, enabled, size);
}

// Where Darling puts the text
static NSRect body(NSRect r) { return NSMakeRect(NSMinX(r), NSMinY(r) + 1, NSWidth(r), NSHeight(r) - 1); }

static BOOL onBlue; // the button that is being drawn has a blue bezel

static void pushButton(id self, SEL s, NSRect r, BOOL main, BOOL pressed, BOOL enabled, BOOL active) {
    onBlue = main && active;
    if (onBlue)
        [[blue(pressed) colorWithAlphaComponent:enabled ? 1 : 0.4] setFill];
    else
        [ink(pressed ? 0.17 : enabled ? 0.085 : 0.045) setFill];
    [rounded(body(r), 7) fill];
}

static void popUpButton(id self, SEL s, NSRect r, BOOL pullsDown, BOOL pressed, BOOL enabled, BOOL active,
                        NSControlSize size) {
    pushButton(self, s, r, NO, pressed, enabled, active);
    NSRect b = body(r);
    CGFloat k = size == NSMiniControlSize    ? 0.75
                : size == NSSmallControlSize ? 0.88
                                             : 1,
            x = NSMaxX(b) - 10 * k, y = NSMidY(b), a = 2.7 * k;
    NSColor *c = ink(enabled ? 0.75 : 0.3);
    if (pullsDown) {
        line((CGFloat[][2]){{x - a, y + a / 2}, {x, y - a / 2}, {x + a, y + a / 2}}, 3, 1.4 * k, c);
        return;
    }
    line((CGFloat[][2]){{x - a, y + 2 * k}, {x, y + 2 * k + a}, {x + a, y + 2 * k}}, 3, 1.4 * k, c);
    line((CGFloat[][2]){{x - a, y - 2 * k}, {x, y - 2 * k - a}, {x + a, y - 2 * k}}, 3, 1.4 * k, c);
}

static void groupBox(id self, SEL s, NSRect r) {
    [ink(0.035) setFill];
    [rounded(r, 10) fill];
}

static void sliderTrack(id self, SEL s, NSRect r, NSRect part, BOOL enabled, BOOL active) {
    [ink(enabled ? 0.1 : 0.05) setFill];
    [rounded(r, 3) fill];
    if (!enabled || NSWidth(part) <= 0 || NSHeight(part) <= 0) return;
    [blue(NO) setFill];
    [rounded(part, 3) fill];
}

static void stepper(id self, SEL s, NSRect r, NSControlSize size, BOOL enabled, BOOL up, BOOL down) {
    BOOL flipped = [NSGraphicsContext currentContext].isFlipped;
    CGFloat way = flipped ? -1 : 1, x = NSMidX(r), h = NSHeight(r), a = size == NSMiniControlSize ? 1.8 : 2.4;
    [ink(enabled ? 0.085 : 0.045) setFill];
    [rounded(r, 6) fill];
    for (int i = 0; i < 2; i++) {
        CGFloat side = i ? -1 : 1, y = NSMidY(r) + way * side * h / 4;
        if (i ? down : up) {
            [NSGraphicsContext saveGraphicsState];
            NSRectClip(NSMakeRect(NSMinX(r), way * side > 0 ? NSMidY(r) : NSMinY(r), NSWidth(r), h / 2));
            [ink(0.12) setFill];
            [rounded(r, 6) fill];
            [NSGraphicsContext restoreGraphicsState];
        }
        line((CGFloat[][2]){{x - a, y - way * side * a / 2},
                            {x, y + way * side * a / 2},
                            {x + a, y - way * side * a / 2}},
             3, 1.4, ink(enabled ? 0.75 : 0.3));
    }
}

// Small buttons and groups of them, as in the bar for finding on a page
static void smallBezel(id self, SEL s, NSRect r, BOOL square, BOOL pressed, BOOL on, NSControlSize size) {
    if (on)
        [blue(pressed) setFill];
    else
        [ink(pressed ? 0.17 : 0.085) setFill];
    [rounded(body(r), 6) fill];
}

static void roundRectBezel(id self, SEL s, NSRect r, BOOL filled, BOOL enabled) {
    [ink(filled ? 0.17 : enabled ? 0.085 : 0.045) setFill];
    [rounded(r, 6) fill];
}

static void strip(id self, SEL s, NSRect r) {
    [ink(0.085) setFill];
    [rounded(r, 6) fill];
}

static void chosenTab(id self, SEL s, NSRect r, NSRect all, BOOL active) {
    [active ? blue(NO) : ink(0.13) setFill];
    [rounded(r, 6) fill];
}

static void segmentLine(id self, SEL s, NSRect r) {
    [ink(0.13) setFill];
    NSRectFillUsingOperation(NSInsetRect(r, 0, 4), NSCompositingOperationSourceOver);
}

// The line between parts of a window is faint. Darling's catalogue has a grey of one half for it.
static void (*old_divider)(NSSplitView *, SEL, NSRect);

static void divider(NSSplitView *self, SEL s, NSRect r) {
    if (self.dividerStyle != NSSplitViewDividerStyleThin) {
        old_divider(self, s, r);
        return;
    }
    [ink(0.12) setFill];
    NSRectFillUsingOperation(r, NSCompositingOperationCopy);
}

// A window's main button is the one with Return as its key, blue while the window is in front. Darling kept the first
// there was, also when its tab went to the back.
static void (*old_button)(NSButtonCell *, SEL, NSRect, NSView *);

static void button(NSButtonCell *self, SEL s, NSRect r, NSView *v) {
    // The grey end of the address field while Reader is on
    if (!self.isBordered && self.backgroundColor) {
        [self.backgroundColor setFill];
        NSRectFillUsingOperation(r, NSCompositingOperationSourceOver);
    }
    NSWindow *w = v.window;
    if (w && [self.keyEquivalent isEqual:@"\r"] && !self.keyEquivalentModifierMask && w.defaultButtonCell != self) {
        NSView *was = w.defaultButtonCell.controlView;
        if (!was || was.window != w || was.isHiddenOrHasHiddenAncestor) [w setDefaultButtonCell:self];
    }
    BOOL was = onBlue;
    onBlue = NO;
    old_button(self, s, r, v);
    onBlue = was;
}

// The label of a check box or radio button begins 20 points after its box does, 4 more than in macOS 10.14.
// The title of a favourite begins 4 points after its icon. A title is white on blue, and a button without a bezel has
// its tint in the title too.
@interface NSButtonCell (SOWToggle)
- (int)_stockToggleKind;
- (BOOL)_hasPlainTextTitle;
@end

@interface NSView (SOWIcon)
- (BOOL)_isShowingIcon;
@end

static CGFloat further(NSButtonCell *c) {
    NSView *v = c.controlView;
    if ([v respondsToSelector:@selector(_isShowingIcon)]) return [v _isShowingIcon] && c.title.length ? 4 : 0;
    return c.imagePosition == NSImageLeft && [c _stockToggleKind] ? 4 : 0;
}

static NSRect (*old_label)(NSButtonCell *, SEL, NSAttributedString *, NSRect, NSView *);
static NSSize (*old_needs)(NSButtonCell *, SEL);

static NSRect label(NSButtonCell *self, SEL s, NSAttributedString *t, NSRect r, NSView *v) {
    CGFloat d = further(self);
    r.origin.x += d;
    r.size.width -= d;
    NSColor *c = onBlue ? [NSColor whiteColor]
                 : !self.isBordered && [v isKindOfClass:[NSButton class]] && [self _hasPlainTextTitle]
                     ? [(NSButton *)v contentTintColor]
                     : nil;
    if (c && t.length) {
        NSMutableAttributedString *m = [[t mutableCopy] autorelease];
        [m addAttribute:NSForegroundColorAttributeName
                  value:self.isEnabled ? c : [c colorWithAlphaComponent:0.5]
                  range:NSMakeRange(0, m.length)];
        t = m;
    } else if (
        !self.isEnabled && !self.isBordered && t.length &&
        [v.superview.superview
            isKindOfClass:
                objc_getClass(
                    "StartPageCollectionSectionTitleView")]) { // off only because there is nothing to fold out: a title all the same
        NSMutableAttributedString *m = [[t mutableCopy] autorelease];
        [m addAttribute:NSForegroundColorAttributeName value:[NSColor labelColor] range:NSMakeRange(0, m.length)];
        t = m;
    }
    return old_label(self, s, t, r, v);
}

// A button made without a font has the system's of 13 points, Darling's a document font of 12.
static id (*old_made)(NSButtonCell *, SEL, NSString *);

static id made(NSButtonCell *self, SEL s, NSString *t) {
    self = old_made(self, s, t);
    if (self.font.pointSize == 12) self.font = [NSFont systemFontOfSize:13];
    return self;
}

static NSSize needs(NSButtonCell *self, SEL s) {
    NSSize n = old_needs(self, s);
    n.width += further(self);
    return n;
}

// Or what was there before shines through, darker every time
static BOOL seeThrough(id self, SEL s) { return NO; }

// A popover: round corners and a shadow (Windows', see setToplevelCornerRadius: in native/appkit), one colour behind
// all of it
@interface SOWPopoverPanel : NSPanel
@end

@implementation SOWPopoverPanel

- (CGFloat)_shapedCornerRadius {
    return 10;
}

@end

void SOWPreparePopover(NSPopover *p) {
    Ivar i = class_getInstanceVariable(objc_getClass("NSPopover"), "_panel");
    if (!i || object_getIvar(p, i)) return;
    NSPanel *n = [[SOWPopoverPanel alloc] initWithContentRect:NSMakeRect(0, 0, 100, 100)
                                                    styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
    n.releasedWhenClosed = NO;
    n.level = NSPopUpMenuWindowLevel;
    object_setIvar(p, i, n);
}

__attribute__((constructor)) static void start(void) {
    Class c = objc_getClass("NSGraphicsStyle");

    struct {
        const char *name;
        IMP f;
    } all[] = {{"drawCheckBoxInRect:state:highlighted:enabled:active:controlSize:", (IMP)checkBox},
               {"drawRadioButtonInRect:state:highlighted:enabled:active:controlSize:", (IMP)radioButton},
               {"drawPushButtonInRect:defaulted:pressed:enabled:active:", (IMP)pushButton},
               {"drawPopUpButtonInRect:pullsDown:pressed:enabled:active:controlSize:", (IMP)popUpButton},
               {"drawAquaBoxInRect:", (IMP)groupBox},
               {"drawAquaSliderTrackInRect:fillRect:enabled:active:", (IMP)sliderTrack},
               {"drawAquaStepperInRect:controlSize:enabled:upHighlighted:downHighlighted:", (IMP)stepper},
               {"drawTexturedBezelInRect:square:pressed:on:controlSize:", (IMP)smallBezel},
               {"drawRoundRectBezelInRect:filled:enabled:", (IMP)roundRectBezel},
               {"drawTexturedSegmentSeparatorInRect:", (IMP)segmentLine},
               {"drawTabStripInRect:", (IMP)strip},
               {"drawSelectedTabInRect:stripRect:active:", (IMP)chosenTab},
               {"drawTabDividerInRect:", (IMP)segmentLine}};

    for (int i = 0; i < (int)(sizeof(all) / sizeof(*all)); i++) {
        Method m = class_getInstanceMethod(c, sel_registerName(all[i].name));
        if (m)
            method_setImplementation(m, all[i].f);
        else
            fprintf(stderr, "[compat] no %s\n", all[i].name);
    }
    {
        Class b = objc_getClass("NSButtonCell");
        class_replaceMethod(b, @selector(isOpaque), (IMP)seeThrough, "c16@0:8");
    }
    {
        Method d = class_getInstanceMethod(objc_getClass("NSButtonCell"), @selector(drawWithFrame:inView:));
        if (d) old_button = (void *)method_setImplementation(d, (IMP)button);
    }
    {
        Class k = objc_getClass("NSButtonCell");
        Method d = class_getInstanceMethod(k, @selector(drawTitle:withFrame:inView:)),
               n = class_getInstanceMethod(k, @selector(cellSize));
        Method i = class_getInstanceMethod(k, @selector(initTextCell:));
        if (i) old_made = (void *)method_setImplementation(i, (IMP)made);
        if (d && n && [k instancesRespondToSelector:@selector(_stockToggleKind)]) {
            old_label = (void *)method_setImplementation(d, (IMP)label);
            old_needs = (void *)method_setImplementation(n, (IMP)needs);
        }
    }
    {
        Method d = class_getInstanceMethod(objc_getClass("NSSplitView"), @selector(drawDividerInRect:));
        if (d) old_divider = (void *)method_setImplementation(d, (IMP)divider);
    }
    for (NSString *n in @[ NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification ]) {
        [[NSNotificationCenter defaultCenter]
            addObserverForName:n
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *e) {
                        [[[e.object defaultButtonCell] controlView] setNeedsDisplay:YES];
                    }];
    }
    // Safari itself: asking for a colour this early ended the processes of pages
    if (!objc_getClass("BrowserWindow")) return;
    // The grey of windows, in the catalogue, where nib files find it too. The first question for a colour fills the
    // catalogue, so that has to come before.
    void (*set)(NSString *, NSString *, NSColor *) = dlsym(RTLD_DEFAULT, "NSColorSetCatalogColor");
    [[NSColor windowBackgroundColor] colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    if (set) {
        set(@"System", @"windowBackgroundColor",
            [NSColor colorWithName:@"windowBackgroundColor"
                   dynamicProvider:^NSColor *(NSAppearance *a) {
                       BOOL night =
                           [[a bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]]
                               isEqual:NSAppearanceNameDarkAqua];
                       CGFloat w = night ? 0.13 : 0.965;
                       return [NSColor colorWithSRGBRed:w green:w blue:w alpha:1];
                   }]);
    } else {
        fprintf(stderr, "[compat] no colour catalogue\n");
    }
}
