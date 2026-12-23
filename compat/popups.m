// Pop-up buttons: where their menu opens, which items can be chosen, and leaving it with Escape.
#import "sow.h"
#define REPLACE(cls, sel, imp) do { Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel)); if (m) *(IMP *)&old_##imp = method_setImplementation(m, (IMP)imp); } while (0)
@interface NSView (PopUp) - (NSArray *)visibleItemArray; - (NSRect)rectForSelectedItem; @end

static CGFloat flippedBy; static BOOL cancelled, byKey; static NSPoint mouse;  // of the menu that is open
static BOOL (*old_track)(NSPopUpButtonCell *, SEL, NSEvent *, NSRect, NSView *, BOOL);
static BOOL track(NSPopUpButtonCell *self, SEL s, NSEvent *e, NSRect f, NSView *v, BOOL untilUp) {
    CGFloat was = flippedBy; flippedBy = v.isFlipped ? NSHeight(v.bounds) : 0;  // Darling puts the menu at the origin of the button's coordinates
    BOOL r = old_track(self, s, e, f, v, untilUp); flippedBy = was; return r;
}

// Darling's window counts the visible items, the button all of them.
static void (*old_selectItem)(NSWindow *, SEL, NSInteger);
static NSView *list(NSWindow *w) { return w.contentView.subviews.firstObject; }
static void selectItem(NSWindow *self, SEL s, NSInteger i) {
    NSArray *all = list(self).menu.itemArray; NSUInteger shown = i >= 0 && i < (NSInteger)all.count ? [[list(self) visibleItemArray] indexOfObjectIdenticalTo:all[i]] : NSNotFound;
    old_selectItem(self, s, shown == NSNotFound ? -1 : (NSInteger)shown);
}
static NSInteger (*old_run)(NSWindow *, SEL, NSEvent *);
static NSInteger run(NSWindow *self, SEL s, NSEvent *e) {
    NSMenu *menu = list(self).menu;
    // An item without an action of its own belongs to the button, so it can be chosen.
    if (menu.autoenablesItems) for (NSMenuItem *i in menu.itemArray) if (!i.action && !i.separatorItem) i.enabled = YES;
    if (flippedBy) { CGFloat row = NSHeight([list(self) rectForSelectedItem]); [self setFrameOrigin:NSMakePoint(NSMinX(self.frame), NSMinY(self.frame) - flippedBy + (row ? floor((flippedBy - row) / 2) : 0))]; }
    NSArray *shown = [[[list(self) visibleItemArray] copy] autorelease]; cancelled = byKey = NO;
    NSInteger i = old_run(self, s, e); return cancelled || i < 0 || i >= (NSInteger)shown.count ? NSNotFound : (NSInteger)[menu indexOfItem:shown[i]];
}
static void (*old_cancel)(NSView *, SEL, id);
static void cancel(NSView *self, SEL s, id sender) { cancelled = YES; old_cancel(self, s, sender); }

// The button's size depends on its items and the chosen one, also when they change after it was laid out.
static void (*old_synced)(NSPopUpButtonCell *, SEL);
static void synced(NSPopUpButtonCell *self, SEL s) { old_synced(self, s); [self.controlView invalidateIntrinsicContentSize]; }

// Darling's menu takes the item under the mouse again and again. After a key it has to wait until the mouse moves.
static void (*old_updateIndex)(NSView *, SEL, NSInteger), (*old_moveUp)(NSView *, SEL, id), (*old_moveDown)(NSView *, SEL, id), (*old_letter)(NSView *, SEL, id);
static void updateIndex(NSView *self, SEL s, NSInteger i) {
    NSPoint p = [NSEvent mouseLocation]; if (byKey && fabs(p.x - mouse.x) < 3 && fabs(p.y - mouse.y) < 3) return;
    byKey = NO; old_updateIndex(self, s, i);
}
static void keyed(void) { byKey = YES; mouse = [NSEvent mouseLocation]; }
static void moveUp(NSView *self, SEL s, id sender) { keyed(); old_moveUp(self, s, sender); }
static void moveDown(NSView *self, SEL s, id sender) { keyed(); old_moveDown(self, s, sender); }
static void letter(NSView *self, SEL s, id text) { old_letter(self, s, text); keyed(); }

// The chosen item is white on the accent colour.
static void (*old_itemText)(id, SEL, NSAttributedString *, NSRect, BOOL, BOOL);
static void itemText(id self, SEL s, NSAttributedString *t, NSRect r, BOOL enabled, BOOL selected) {
    if (selected && t.length) { t = [[t mutableCopy] autorelease]; [(id)t addAttribute:NSForegroundColorAttributeName value:[NSColor selectedMenuItemTextColor] range:NSMakeRange(0, t.length)]; }
    old_itemText(self, s, t, r, enabled, selected);
}

__attribute__((constructor)) static void install(void) {
    REPLACE("NSPopUpButtonCell", "trackMouse:inRect:ofView:untilMouseUp:", track);
    REPLACE("NSPopUpWindow", "selectItemAtIndex:", selectItem);
    REPLACE("NSPopUpWindow", "runTrackingWithEvent:", run);
    REPLACE("NSPopUpView", "cancel:", cancel);
    REPLACE("NSPopUpButtonCell", "synchronizeTitleAndSelectedItem", synced);
    REPLACE("NSPopUpView", "updateSelectedIndex:", updateIndex); REPLACE("NSPopUpView", "insertText:", letter);
    REPLACE("NSPopUpView", "moveUp:", moveUp); REPLACE("NSPopUpView", "moveDown:", moveDown);
    REPLACE("NSGraphicsStyle", "drawAttributedMenuItemText:inRect:enabled:selected:", itemText);
}
