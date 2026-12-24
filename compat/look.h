// What the parts of the browser window's look share: look.m (the toolbar), titlebar.m and glass.m.
#pragma once
#import "sow.h"

void SOWInstallTitleBar(void); // titlebar.m
void SOWInstallGlass(void);    // glass.m

enum { BarHeight = 52, PlateHeight = 36, ButtonsWidth = 92, Edge = 8, Gap = 8 };

@interface NSObject (Bar)
- (void)_titlebarVisibilityChanged;
- (void)_updateStandardWindowButtons;
- (NSToolbar *)toolbar;
- (NSView *)_view;
- (NSView *)_enclosingView;
- (NSView *)_contentView;
- (void)_setItemViewFrame:(NSRect)r;
- (CGFloat)_expandWidth:(CGFloat)w;
- (NSSize)constrainedSize;
- (void)layoutViews;
@end

static inline BOOL unified(NSWindow *w) {
    static Class c;
    if (!c) c = objc_getClass("BrowserWindow");
    return c && [w isKindOfClass:c] && w.toolbar.visible;
}

static inline BOOL inBar(NSView *v) {
    for (NSView *s = v; s; s = s.superview)
        if (!strcmp(object_getClassName(s), "NSToolbarView")) return unified(v.window);
    return NO;
}

static inline BOOL dark(NSView *v) {
    return
        [[v.effectiveAppearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]]
            isEqual:NSAppearanceNameDarkAqua];
}

static inline NSColor *barColor(NSView *v) { return [NSColor colorWithCalibratedWhite:dark(v) ? 0.16 : 0.96 alpha:1]; }
