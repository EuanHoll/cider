// A table whose nib asks for source list highlighting is a source list (macOS 11): its rows are 24, 28 or 32 points high.
#import "sow.h"

#define REPLACE(cls, sel, imp) do { Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(sel)); if (m) *(IMP *)&old_##imp = method_setImplementation(m, (IMP)imp); } while (0)
@interface NSTableView (Heights) - (CGFloat)_effectiveRowHeight; - (void)_updateLayoutForStyledRowHeightChange; @end

static NSInteger (*old_style)(NSTableView *, SEL);
static NSInteger style(NSTableView *self, SEL s) { return self.selectionHighlightStyle == NSTableViewSelectionHighlightStyleSourceList ? NSTableViewStyleSourceList : old_style(self, s); }
static void (*old_reload)(NSTableView *, SEL);
static void reload(NSTableView *self, SEL s) {
    if (self.rowSizeStyle != NSTableViewRowSizeStyleCustom && self.style == NSTableViewStyleSourceList && self._effectiveRowHeight < 24) [self _updateLayoutForStyledRowHeightChange];
    old_reload(self, s);
}
__attribute__((constructor)) static void install(void) {
    REPLACE("NSTableView", "style", style);
    REPLACE("NSTableView", "reloadData", reload);
}
