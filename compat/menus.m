// Menus and pop-up lists as they are on macOS now: more room for each item, the chosen one in a rounded field that
// leaves the edges free, lines that do not reach the sides, thin arrows. Darling's are those of 2018.
#import "sow.h"

// Free beside the field; how much higher than Darling's a row is
enum { Side = 5, More = 5 };

static BOOL dark(void) {
    return [[(NSAppearance.currentAppearance ?: NSApp.effectiveAppearance) bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua, NSAppearanceNameDarkAqua
    ]] isEqual:NSAppearanceNameDarkAqua];
}

static void field(NSRect r, CGFloat radius) {
    [[NSColor colorWithSRGBRed:0 green:.43 blue:.93 alpha:1] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius] fill];
}

static NSFont *(*old_menuFont)(id, SEL, CGFloat);

static NSFont *menuFont(id self, SEL s, CGFloat size) { return old_menuFont(self, s, size == 14 ? 13 : size); }

static NSFont *(*old_barFont)(id, SEL, CGFloat);

static NSFont *barFont(id self, SEL s, CGFloat size) { return old_barFont(self, s, size > 0 ? size : 13); }

static CGFloat (*old_row)(id, SEL), (*old_corner)(id, SEL), (*old_trailing)(id, SEL), (*old_keyMargin)(id, SEL);

static CGFloat row(id self, SEL s) { return old_row(self, s) + More; }

// As round as Windows makes the window
static CGFloat corner(id self, SEL s) { return 8; }

static CGFloat trailing(id self, SEL s) { return 24; }

static CGFloat keyMargin(id self, SEL s) { return 14; }

static NSSize (*old_gutter)(id, SEL);

static NSSize gutter(id self, SEL s) {
    NSSize z = old_gutter(self, s);
    z.width = 25;
    return z;
}

static void (*old_selection)(id, SEL, NSRect, BOOL);

static void selection(id self, SEL s, NSRect r, BOOL enabled) {
    if (enabled) field(NSInsetRect(r, Side, 0), 5);
}

static void (*old_barItem)(id, SEL, NSRect, BOOL, BOOL);

static void barItem(id self, SEL s, NSRect r, BOOL hover, BOOL selected) {
    if (hover || selected) field(NSInsetRect(r, 0, 1), 5);
}

static void (*old_line)(id, SEL, NSRect);

static void line(id self, SEL s, NSRect r) {
    [[NSColor colorWithSRGBRed:dark() green:dark() blue:dark() alpha:dark() ? .16 : .12] setFill];
    NSRectFillUsingOperation(NSMakeRect(NSMinX(r) + 14, floor(NSMidY(r)), NSWidth(r) - 28, 1),
                             NSCompositingOperationSourceOver);
}

static void (*old_arrow)(id, SEL, NSRect, BOOL, BOOL);

static void arrow(id self, SEL s, NSRect r, BOOL enabled, BOOL selected) {
    [enabled ? selected ? NSColor.selectedMenuItemTextColor : [NSColor secondaryLabelColor]
             : [NSColor disabledControlTextColor] set];
    NSBezierPath *p = [NSBezierPath bezierPath];
    CGFloat x = NSMaxX(r) - 1.5, y = NSMidY(r);
    [p moveToPoint:NSMakePoint(x - 4, y - 4)];
    [p lineToPoint:NSMakePoint(x, y)];
    [p lineToPoint:NSMakePoint(x - 4, y + 4)];
    p.lineWidth = 1.6;
    p.lineCapStyle = NSLineCapStyleRound;
    p.lineJoinStyle = NSLineJoinStyleRound;
    [p stroke];
}

static void (*old_mark)(id, SEL, BOOL, NSRect, NSColor *);

static void mark(id self, SEL s, BOOL check, NSRect r, NSColor *c) {
    CGFloat down = floor(NSHeight(r) / 2 - 8.5);
    r.origin.x += 3;
    r.origin.y += [NSGraphicsContext currentContext].isFlipped ? down : -down;
    old_mark(self, s, check, r, c);
}

// A pop-up button's list works out its rows itself, and keeps where they are.
static NSSize (*old_listSize)(NSView *, SEL, NSArray *);

static NSSize listSize(NSView *self, SEL s, NSArray *items) {
    Ivar kept = class_getInstanceVariable(object_getClass(self), "_cachedItemRects");
    BOOL had = !kept || object_getIvar(self, kept);
    NSSize z = old_listSize(self, s, items);
    NSMutableArray *rows = had ? nil : object_getIvar(self, kept);
    CGFloat more = 0;
    for (NSUInteger i = 0; i < items.count; i++) {
        CGFloat by = [items[i] isSeparatorItem] ? 0 : More;
        if (i < rows.count) {
            NSRect r = [rows[i] rectValue];
            r.origin.y += more;
            r.size.height += by;
            rows[i] = [NSValue valueWithRect:r];
        }
        more += by;
    }
    z.height += more;
    return z;
}

__attribute__((constructor)) static void install(void) {
    Method f = class_getClassMethod([NSFont class], @selector(menuFontOfSize:));
    if (f) old_menuFont = (void *)method_setImplementation(f, (IMP)menuFont);
    if ((f = class_getClassMethod([NSFont class], @selector(menuBarFontOfSize:))))
        old_barFont = (void *)method_setImplementation(f, (IMP)barFont);
    REPLACE("NSSubmenuView", "itemRowHeight", row);
    REPLACE("NSGraphicsStyle", "menuWindowCornerRadius", corner);
    REPLACE("NSGraphicsStyle", "menuItemTrailingMargin", trailing);
    REPLACE("NSGraphicsStyle", "menuItemKeyEquivalentRightMargin", keyMargin);
    REPLACE("NSGraphicsStyle", "menuItemGutterSize", gutter);
    REPLACE("NSGraphicsStyle", "drawMenuSelectionInRect:enabled:", selection);
    REPLACE("NSGraphicsStyle", "drawMenuBarItemBorderInRect:hover:selected:", barItem);
    REPLACE("NSGraphicsStyle", "drawMenuSeparatorInRect:", line);
    REPLACE("NSGraphicsStyle", "drawMenuBranchArrowInRect:enabled:selected:", arrow);
    REPLACE("NSGraphicsStyle", "drawMenuStateGlyphIsCheck:inRect:color:", mark);
    REPLACE("NSPopUpView", "sizeForMenuItems:", listSize);
}
