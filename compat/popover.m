// Darling's popovers ignored their behavior: a click elsewhere or Escape did not close them. They could also reach
// past the screen's edge.
#import "sow.h"
#import <objc/runtime.h>

static char watchKey;

static NSWindow *panelOf(id self) {
    Ivar i = class_getInstanceVariable(objc_getClass("NSPopover"), "_panel");
    return i ? object_getIvar(self, i) : nil;
}

static void unwatch(id self) {
    id w = objc_getAssociatedObject(self, &watchKey);
    if (w) {
        [NSEvent removeMonitor:w];
        objc_setAssociatedObject(self, &watchKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
}

extern void SOWPreparePopover(NSPopover *p); // controlslook.m
// Where it was opened: the view, the place in it and the side (on the screen). A new size of the content while the
// popover is open was only written down; its window stayed as it was, so what the content got later (the results of
// the page menu, a pane that unfolds) was cut off.
static char placeKey;
@interface SOWPlace : NSObject {
@public
    NSView *view;
    NSRect rect;
    NSRectEdge edge;
}
@end

@implementation SOWPlace

- (void)dealloc {
    [view release];
    [super dealloc];
}

@end

static void keepOnScreen(NSWindow *panel, NSView *v, NSRect f) {
    NSRect all = (v.window.screen ?: [NSScreen mainScreen]).visibleFrame;
    if (!NSContainsRect(all, f) && all.size.width > 0) {
        f.origin.x = MAX(NSMinX(all), MIN(NSMinX(f), NSMaxX(all) - NSWidth(f)));
        f.origin.y = MAX(NSMinY(all), MIN(NSMinY(f), NSMaxY(all) - NSHeight(f)));
    }
    if (!NSEqualRects(f, panel.frame)) [panel setFrame:f display:YES];
}

static void (*old_resize)(id, SEL, NSSize);

static void resize(NSPopover *self, SEL s, NSSize z) {
    old_resize(self, s, z);
    SOWPlace *p = objc_getAssociatedObject(self, &placeKey);
    NSWindow *panel = panelOf(self);
    if (!p || !panel.visible || !p->view.window || z.width < 1 || z.height < 1) return;
    NSRect a = [p->view.window convertRectToScreen:[p->view convertRect:p->rect toView:nil]];
    NSPoint o = {NSMidX(a) - z.width / 2, NSMidY(a) - z.height / 2};
    if (p->edge == NSMinXEdge)
        o.x = NSMinX(a) - z.width;
    else if (p->edge == NSMaxXEdge)
        o.x = NSMaxX(a);
    else if (p->edge == NSMinYEdge)
        o.y = NSMinY(a) - z.height;
    else
        o.y = NSMaxY(a);
    keepOnScreen(panel, p->view, (NSRect){o, z});
}

static NSView *positioningView(id self, SEL s) {
    SOWPlace *p = objc_getAssociatedObject(self, &placeKey);
    return p ? p->view : nil;
}

static void (*old_show)(id, SEL, NSRect, NSView *, NSRectEdge);

static void show(NSPopover *self, SEL s, NSRect r, NSView *v, NSRectEdge edge) {
    if (NSIsEmptyRect(r)) r = v.bounds;
    SOWPlace *p = [[SOWPlace new] autorelease];
    p->view = [v retain];
    p->rect = r;
    p->edge = !v.isFlipped ? edge : edge == NSMinYEdge ? NSMaxYEdge : edge == NSMaxYEdge ? NSMinYEdge : edge;
    objc_setAssociatedObject(self, &placeKey, p, OBJC_ASSOCIATION_RETAIN);
    SOWPreparePopover(self);
    old_show(self, s, r, v, edge);
    NSWindow *panel = panelOf(self);
    if (!panel) return;
    // The size was set while it opened
    if (!NSEqualSizes(self.contentSize, NSZeroSize) && !NSEqualSizes(self.contentSize, panel.frame.size))
        resize(self, @selector(setContentSize:), self.contentSize);
    keepOnScreen(panel, v, panel.frame);
    unwatch(self);
    __block NSPopover *me = self;
    if (self.behavior == NSPopoverBehaviorApplicationDefined) return;
    id w = [NSEvent
        addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskKeyDown
                                     handler:^NSEvent *(NSEvent *e) {
                                         if (e.type == NSEventTypeKeyDown) {
                                             if (e.keyCode != 53) return e;
                                             [me performClose:nil];
                                             return nil;
                                         }
                                         for (NSWindow *a = e.window; a; a = a.parentWindow)
                                             if (a == panel) return e;
                                         if (e.window && e.window.level >= panel.level)
                                             return e; // a menu or another popover that this one opened
                                         [me performClose:nil];
                                         return e;
                                     }];
    objc_setAssociatedObject(self, &watchKey, w, OBJC_ASSOCIATION_RETAIN);
}

static void (*old_close)(id, SEL);

static void closed(id self, SEL s) {
    [[self retain] autorelease];
    unwatch(self);
    old_close(self, s);
    if (![(NSPopover *)self isShown]) objc_setAssociatedObject(self, &placeKey, nil, OBJC_ASSOCIATION_RETAIN);
}

static void (*old_gone)(id, SEL);

static void gone(id self, SEL s) {
    unwatch(self);
    old_gone(self, s);
}

// The page's colour is set from in here, which closes the popover and freed its controller while it was still at
// work.
static void (*old_colour)(id, SEL, id, id);

static void colour(id self, SEL s, id a, id b) {
    [[self retain] autorelease];
    old_colour(self, s, a, b);
}

__attribute__((constructor)) static void SOWInstallPopover(void) {
    REPLACE("NSPopover", "showRelativeToRect:ofView:preferredEdge:", show);
    REPLACE("NSPopover", "dealloc", gone);
    REPLACE("NSPopover", "setContentSize:", resize);
    class_addMethod(objc_getClass("NSPopover"), sel_registerName("positioningView"), (IMP)positioningView, "@16@0:8");
    REPLACE("NSColorPopoverController", "_colorPickerMatrixView:didChooseColor:", colour);
    Method m = class_getInstanceMethod(objc_getClass("NSPopover"), @selector(close));
    if (m) old_close = (void *)method_setImplementation(m, (IMP)closed);
}

// Where a page's text field is. Safari puts its list of passwords and suggestions there; without this it opened in
// the corner of the page.
static id (*old_control)(id, SEL, NSDictionary *);

static id control(id self, SEL s, NSDictionary *d) {
    static NSString *const keys[] = {@"ControlRectLeft", @"ControlRectTop", @"ControlRectWidth", @"ControlRectHeight"};
    static const char *const names[] = {"_rectLeft", "_rectTop", "_rectWidth", "_rectHeight"};
    self = old_control(self, s, d);
    if (!self) return nil;
    for (int i = 0; i < 4; i++) {
        Ivar v = class_getInstanceVariable(object_getClass(self), names[i]);
        NSNumber *n = d[keys[i]];
        if (!v || ivar_getTypeEncoding(v)[0] != 'd' || ![n isKindOfClass:[NSNumber class]]) continue;
        double *at = (double *)((char *)self + ivar_getOffset(v));
        if (!*at) *at = n.doubleValue;
    }
    return self;
}

__attribute__((constructor)) static void SOWInstallControls(void) {
    Method m = class_getInstanceMethod(objc_getClass("WBSFormControlMetadata"), @selector(initWithDictionary:));
    if (m) old_control = (void *)method_setImplementation(m, (IMP)control);
}
