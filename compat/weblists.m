// The windows a page's own fields open, the list of a field with proposals and the calendar of a date field: round
// corners and a shadow as macOS gives them, and in the list a selection like that of a menu, text that does not begin
// at the very edge, and no scroll bar where nothing scrolls.
#import "sow.h"

static CGFloat radius(id self, SEL s) { return 8; }

static void selection(NSTableRowView *self, SEL s, NSRect r) {
    [[NSColor colorWithDeviceRed:0 green:0.48 blue:1 alpha:1] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 5, 0) xRadius:5 yRadius:5] fill];
}

static void (*old_layout)(NSView *, SEL);

static void layout(NSView *self, SEL s) {
    self.enclosingScrollView.autohidesScrollers = YES;
    old_layout(self, s);
    for (NSView *v in self.subviews) {
        NSRect f = v.frame;
        if (f.origin.x < 10 && NSWidth(f) > 40) {
            CGFloat d = 10 - f.origin.x;
            f.origin.x += d;
            f.size.width -= 2 * d;
            v.frame = f;
        }
    }
}

// The page keeps the keyboard, but the choice is blue and its text white
static BOOL yes(id self, SEL s) { return YES; }

// They ask for a title without showing one, only for its round corners. Windows gave them the edge that a window is
// resized with.
static id (*old_init[2])(id, SEL, NSRect, NSWindowStyleMask, NSBackingStoreType, BOOL);

static id initList(id self, SEL s, NSRect r, NSWindowStyleMask m, NSBackingStoreType b, BOOL d) {
    return old_init[0](self, s, r, NSWindowStyleMaskBorderless, b, d);
}

static id initDate(id self, SEL s, NSRect r, NSWindowStyleMask m, NSBackingStoreType b, BOOL d) {
    return old_init[1](self, s, r, NSWindowStyleMaskBorderless, b, d);
}

__attribute__((constructor)) static void start(void) {
    const char *all[] = {"WKDataListSuggestionWindow", "WKDateTimePickerWindow"};
    if (!objc_getClass(all[0])) return;
    for (int i = 0; i < 2; i++) {
        Class c = objc_getClass(all[i]);
        if (c) class_addMethod(c, sel_registerName("_shapedCornerRadius"), (IMP)radius, "d@:");
    }
    for (int i = 0; i < 2; i++) {
        Class c = objc_getClass(all[i]);
        SEL n = @selector(initWithContentRect:styleMask:backing:defer:);
        Method m = class_getInstanceMethod(c, n);
        if (m && m != class_getInstanceMethod([NSWindow class], n))
            old_init[i] = (void *)method_setImplementation(m, i ? (IMP)initDate : (IMP)initList);
    }
    class_addMethod(objc_getClass("WKDataListSuggestionTableRowView"), @selector(isEmphasized), (IMP)yes, "c@:");
    Method m =
        class_getInstanceMethod(objc_getClass("WKDataListSuggestionTableRowView"), @selector(drawSelectionInRect:));
    if (m) method_setImplementation(m, (IMP)selection);
    if ((m = class_getInstanceMethod(objc_getClass("WKDataListSuggestionView"), @selector(layout))))
        old_layout = (void *)method_setImplementation(m, (IMP)layout);
}
