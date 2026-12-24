// NSVisualEffectView: the plain colour of each material instead of the window's grey for all of them, with rounded
// corners.
#import "sow.h"

@implementation NSVisualEffectView (SOWMaterial)
SOW_DOUBLE(_materialCornerRadius, sow_setRadius, 0)

- (void)_setMaterialCornerRadius:(CGFloat)r {
    [self sow_setRadius:r];
    [self setNeedsDisplay:YES];
}

@end

static void draw(NSVisualEffectView *self, SEL s, NSRect r) {
    NSColor *c;
    switch (self.material) {
    case NSVisualEffectMaterialSelection:
        c = self.emphasized ? NSColor.selectedContentBackgroundColor
                            : NSColor.unemphasizedSelectedContentBackgroundColor;
        break;
    case NSVisualEffectMaterialContentBackground: c = NSColor.controlBackgroundColor; break;
    case NSVisualEffectMaterialMenu:
    case NSVisualEffectMaterialPopover:
    case NSVisualEffectMaterialToolTip: {
        BOOL dark = [self.effectiveAppearance.name rangeOfString:@"Dark"].length != 0;
        c = [NSColor colorWithCalibratedWhite:dark ? 0.17 : 0.98 alpha:1];
        break;
    }
    default:
        // A card on the start page lets what is behind it through. Safari's own white over it is there only until
        // the first click on the card.
        if ([self.superview isKindOfClass:objc_getClass("StartPageCollectionView")]) {
            c = [NSColor
                colorWithCalibratedWhite:1
                                   alpha:[self.effectiveAppearance.name rangeOfString:@"Dark"].length ? 0.08 : 0.6];
        } else {
            c = NSColor.windowBackgroundColor;
        }
    }
    [c setFill];
    CGFloat radius = self._materialCornerRadius ?: self.layer.cornerRadius;
    // Rows are rounded in macOS 26
    if (!radius && self.material == NSVisualEffectMaterialSelection && NSWidth(self.bounds) > 100) radius = 8;
    radius = MIN(radius, NSHeight(self.bounds) / 2);
    if (radius > 0)
        [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:radius yRadius:radius] fill];
    else
        NSRectFill(r);
}

// The panel behind the address bar's suggestions
static void drawPanel(NSView *self, SEL s, NSRect r) {
    BOOL dark = [self.effectiveAppearance.name rangeOfString:@"Dark"].length != 0;
    [[NSColor colorWithCalibratedWhite:dark ? 0.17 : 0.985 alpha:1] setFill];
    NSRectFill(r);
}

__attribute__((constructor)) static void SOWInstallEffects(void) {
    if (objc_getClass("NSGlassView")) {
        class_addMethod(objc_getClass("NSGlassView"), @selector(drawRect:), (IMP)drawPanel,
                        "v48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16");
    }
    Class c = objc_getClass("NSVisualEffectView");
    Method m = class_getInstanceMethod(c, @selector(drawRect:));
    if (m) method_setImplementation(m, (IMP)draw);
    for (NSString *k in @[ @"setMaterial:", @"setEmphasized:" ]) { // both change what is drawn
        SEL s = NSSelectorFromString(k);
        Method set = class_getInstanceMethod(c, s);
        if (!set) continue;
        void (*old)(id, SEL, long) = (void *)method_getImplementation(set);
        method_setImplementation(set, imp_implementationWithBlock(^(NSView *v, long x) {
                                     old(v, s, x);
                                     [v setNeedsDisplay:YES];
                                 }));
    }
}
