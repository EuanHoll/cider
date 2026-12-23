// A table whose nib asks for source list highlighting is a source list (macOS 11): its rows are 24, 28 or 32 points high, with rounded selection.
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
// The selected row is a rounded shape clear of the edges, and what expands a row is a thin chevron.
static BOOL quiet;
static NSInteger (*old_highlight)(NSTableRowView *, SEL);
static NSInteger highlight(NSTableRowView *self, SEL s) { return quiet ? NSTableViewSelectionHighlightStyleNone : old_highlight(self, s); }
static void (*old_drawRow)(NSTableView *, SEL, NSInteger, NSRect);
static void drawRow(NSTableView *self, SEL s, NSInteger row, NSRect clip) {
    if (self.style != NSTableViewStyleSourceList || quiet) { old_drawRow(self, s, row, clip); return; }
    NSTableRowView *v = [self rowViewAtRow:row makeIfNecessary:NO];
    if ([self isRowSelected:row]) {
        [v.emphasized ? NSColor.selectedContentBackgroundColor : [NSColor.labelColor colorWithAlphaComponent:0.09] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(NSIntersectionRect([self rectOfRow:row], [self visibleRect]), 9, 0) xRadius:8 yRadius:8] fill];
    }
    quiet = YES; @try { old_drawRow(self, s, row, clip); } @finally { quiet = NO; }
}
static void (*old_drawOutline)(NSOutlineView *, SEL, NSInteger);
static void drawOutline(NSOutlineView *self, SEL s, NSInteger row) {
    if (self.style != NSTableViewStyleSourceList) { old_drawOutline(self, s, row); return; }
    NSRect r = [self frameOfOutlineCellAtRow:row]; if (NSIsEmptyRect(r)) return;
    id up = [self parentForItem:[self itemAtRow:row]];  // what is in a group is not indented
    BOOL grouped = up && [self.delegate respondsToSelector:@selector(outlineView:isGroupItem:)] && [self.delegate outlineView:self isGroupItem:up];
    CGFloat x = NSMidX(r) - (grouped ? self.indentationPerLevel : 0), y = NSMidY(r), d = 3.5; NSBezierPath *p = [NSBezierPath bezierPath];
    if ([self isItemExpanded:[self itemAtRow:row]]) { [p moveToPoint:NSMakePoint(x - d, y - d / 2)]; [p lineToPoint:NSMakePoint(x, y + d / 2)]; [p lineToPoint:NSMakePoint(x + d, y - d / 2)]; }
    else { [p moveToPoint:NSMakePoint(x - d / 2, y - d)]; [p lineToPoint:NSMakePoint(x + d / 2, y)]; [p lineToPoint:NSMakePoint(x - d / 2, y + d)]; }
    p.lineWidth = 1.5; p.lineCapStyle = NSRoundLineCapStyle; p.lineJoinStyle = NSRoundLineJoinStyle; [NSColor.secondaryLabelColor setStroke]; [p stroke];
}
__attribute__((constructor)) static void install(void) {
    REPLACE("NSTableView", "style", style);
    REPLACE("NSTableView", "reloadData", reload);
    REPLACE("NSTableRowView", "selectionHighlightStyle", highlight);
    REPLACE("NSTableView", "drawRow:clipRect:", drawRow);
    REPLACE("NSOutlineView", "_drawOutlineCellAtRow:", drawOutline);
}
