// Tool tips: Darling's are the yellow box of old Windows, most of it hidden behind a white field, up and to the right of the pointer. On a Mac: light grey
// (dark in the dark look), with small round corners and a shadow (Windows', see setToplevelCornerRadius: in native/appkit), below the pointer.
// WebKit leaves its tool tip area where it is when the pointer goes on to something without a text, and only says "left" in a way that Darling does not hear:
// the last text came up at places that have none. So the text is asked for again before it shows, and while it does.
#import "sow.h"
#import <objc/message.h>

@interface NSToolTipWindow : NSWindow - (NSTrackingArea *)_trackingArea; - (NSWindow *)_trackingWindow; - (void)_dismiss; - (NSString *)toolTip; @end
@interface NSTrackingArea (SOWTip) - (NSView *)_view; - (NSInteger)_tag; @end
@interface NSToolTipWindow (SOWLook) @end
@implementation NSToolTipWindow (SOWLook) - (CGFloat)_shapedCornerRadius { return 4; } @end
enum { Across = 7, Above = 3, Widest = 300, Below = 20 };

static BOOL holds(NSToolTipWindow *w) {                 // the place still has this text
    NSTrackingArea *a = w._trackingArea; id owner = a.owner; NSView *v = a._view; if (!a || ![v isKindOfClass:objc_getClass("WKWebView")] || ![owner respondsToSelector:@selector(view:stringForToolTip:point:userData:)]) return YES;
    NSString *now = [owner view:v stringForToolTip:a._tag point:[v convertPoint:w._trackingWindow.mouseLocationOutsideOfEventStream fromView:nil] userData:(void *)a.userInfo]; return now.length && [now isEqual:w.toolTip];
}
@interface NSToolTipWindow (SOWCheck) @end
@implementation NSToolTipWindow (SOWCheck) - (void)sow_check { if (!self.visible) return; if (!holds(self)) [self _dismiss]; else [self performSelector:@selector(sow_check) withObject:nil afterDelay:0.1]; } @end
static void (*old_front)(NSWindow *, SEL, id);
static void front(NSToolTipWindow *self, SEL s, id sender) {
    if (!holds(self)) { [self _dismiss]; return; }
    NSTextField *text = nil; BOOL done = YES; object_getInstanceVariable(self, "_textField", (void **)&text); Ivar sized = class_getInstanceVariable(object_getClass(self), "_sizeAdjusted"); BOOL *at = sized ? (BOOL *)((char *)self + ivar_getOffset(sized)) : &done;
    if (text && !*at) {
        BOOL dark = [[NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
        self.backgroundColor = [NSColor colorWithCalibratedWhite:dark ? 0.2 : 0.965 alpha:1]; text.drawsBackground = NO; text.textColor = [NSColor colorWithCalibratedWhite:dark ? 0.92 : 0.13 alpha:1]; [(NSCell *)text.cell setWraps:YES];
        NSView *frame = self.contentView.superview; if ([frame respondsToSelector:sel_registerName("setWindowBorderType:")]) ((void (*)(id, SEL, int))objc_msgSend)(frame, sel_registerName("setWindowBorderType:"), 0);
        NSSize size = [text.cell cellSizeForBounds:NSMakeRect(0, 0, Widest, 10000)]; size.width = ceil(MIN(size.width, Widest)); size.height = ceil(size.height);
        NSPoint p = [NSEvent mouseLocation]; NSRect screen = NSScreen.mainScreen.visibleFrame; for (NSScreen *each in NSScreen.screens) if (NSMouseInRect(p, each.frame, NO)) screen = each.visibleFrame;
        NSRect r = NSMakeRect(p.x, p.y - Below - size.height - 2 * Above, size.width + 2 * Across, size.height + 2 * Above);
        if (NSMinY(r) < NSMinY(screen)) r.origin.y = p.y + 8; r.origin.x = MAX(NSMinX(screen), MIN(r.origin.x, NSMaxX(screen) - r.size.width));
        [self setFrame:r display:YES]; text.frame = NSMakeRect(Across, Above, size.width, size.height); *at = YES;
    }
    old_front(self, s, sender); [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(sow_check) object:nil]; [self performSelector:@selector(sow_check) withObject:nil afterDelay:0.1];
}
// A new text for the place where the pointer already rests: its delay starts now, not with the next move.
@interface NSWindow (SOWTip) - (BOOL)platformWindowSetCursorEvent:(id)w; @end
static NSToolTipTag (*old_add)(NSView *, SEL, NSRect, id, void *);
static NSToolTipTag add(NSView *self, SEL s, NSRect r, id owner, void *data) {
    NSToolTipTag tag = old_add(self, s, r, owner, data); NSWindow *w = self.window;
    if (w && [self isKindOfClass:objc_getClass("WKWebView")] && NSPointInRect([self convertPoint:w.mouseLocationOutsideOfEventStream fromView:nil], self.visibleRect)) dispatch_async(dispatch_get_main_queue(), ^{ if (w.visible) [w platformWindowSetCursorEvent:nil]; });
    return tag;
}
__attribute__((constructor)) static void start(void) { Method m = class_getInstanceMethod(objc_getClass("NSToolTipWindow"), @selector(orderFront:)); if (m && class_getInstanceMethod(objc_getClass("NSWindow"), @selector(orderFront:)) != m) old_front = (void *)method_setImplementation(m, (IMP)front);
    m = class_getInstanceMethod(NSView.class, @selector(addToolTipRect:owner:userData:)); if (m) old_add = (void *)method_setImplementation(m, (IMP)add);
}

// The card with a tab's picture and name, below the tab where the pointer rests: its glass has round corners, and the window behind them showed as a square
// with a grey line. Windows rounds the window now, and what is behind the glass has the glass's colour (drawPanel in effects.m).
// Safari counts on the window to follow its content, also to a smaller size: from a card with a picture to one with only the name.
static CGFloat cardRadius(id self, SEL s) { return 10; }
static void (*old_place)(id, SEL, NSRect, NSWindow *);
static void fit(NSWindow *w) {                          // the top stays where it is, below the tab
    [w.contentView layoutSubtreeIfNeeded]; NSSize size = w.contentView.fittingSize; size = NSMakeSize(ceil(size.width), ceil(size.height)); NSRect f = w.frame; if (size.width < 20 || size.height < 20 || NSEqualSizes(size, f.size)) return;
    f.origin.y = NSMaxY(f) - size.height; f.size = size; [w setFrame:f display:YES];
}
static void place(id self, SEL s, NSRect tab, NSWindow *over) {
    NSWindow *w = nil; unsigned n; Ivar *all = class_copyIvarList(object_getClass(self), &n); for (unsigned i = 0; i < n && !w; i++) if (ivar_getTypeEncoding(all[i])[0] == '@') { id o = object_getIvar(self, all[i]); if ([o isKindOfClass:objc_getClass("_TabPreviewWindow")]) w = o; } free(all);
    if (!w) { old_place(self, s, tab, over); return; } BOOL dark = [[w.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] isEqual:NSAppearanceNameDarkAqua];
    w.backgroundColor = [NSColor colorWithCalibratedWhite:dark ? 0.17 : 0.985 alpha:1]; fit(w); old_place(self, s, tab, over); dispatch_async(dispatch_get_main_queue(), ^{ fit(w); });
}
__attribute__((constructor)) static void startCard(void) {
    Class c = objc_getClass("_TabPreviewWindow"); if (c) class_addMethod(c, sel_registerName("_shapedCornerRadius"), (IMP)cardRadius, "d@:");
    Method m = class_getInstanceMethod(objc_getClass("TabPreviewWindowController"), sel_registerName("_positionPreviewWindowWithTabScreenRect:parentWindow:")); if (m) old_place = (void *)method_setImplementation(m, (IMP)place);
}
