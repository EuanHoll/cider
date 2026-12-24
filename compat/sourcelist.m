// A table whose nib asks for source list highlighting is a source list (macOS 11): its rows are 24, 28 or 32 points
// high, with rounded selection.
#import "sow.h"
#import <objc/message.h>

@interface NSTableView (Heights)
- (CGFloat)_effectiveRowHeight;
- (void)_updateLayoutForStyledRowHeightChange;
- (void)_setSelectedRowIndexes:(NSIndexSet *)rows announce:(BOOL)yes;
@end

static NSInteger (*old_style)(NSTableView *, SEL);

static NSInteger style(NSTableView *self, SEL s) {
    return self.selectionHighlightStyle == NSTableViewSelectionHighlightStyleSourceList ? NSTableViewStyleSourceList
                                                                                        : old_style(self, s);
}

static void (*old_reload)(NSTableView *, SEL);

static void reload(NSTableView *self, SEL s) {
    if (self.rowSizeStyle != NSTableViewRowSizeStyleCustom && self.style == NSTableViewStyleSourceList &&
        self._effectiveRowHeight < 24)
        [self _updateLayoutForStyledRowHeightChange];
    // The sidebar's bookmarks: Safari shows another folder in the same table and puts a selection back itself where
    // it wants one. The old one stayed on its row, a heading by then.
    if ([self isKindOfClass:objc_getClass("AnnotatedBookmarksSidebarTableView")] && self.selectedRowIndexes.count)
        [self _setSelectedRowIndexes:[NSIndexSet indexSet] announce:NO];
    old_reload(self, s);
}

// It has the sidebar's grey, not the white of other lists.
static void (*old_ground)(NSTableView *, SEL, NSRect);

static void ground(NSTableView *self, SEL s, NSRect r) {
    NSColor *c = self.backgroundColor;
    if (![c.colorSpaceName isEqual:NSNamedColorSpace] ||
        ![c.colorNameComponent isEqual:@"_sourceListBackgroundColor"]) {
        old_ground(self, s, r);
        return;
    }
    [NSColor.windowBackgroundColor setFill];
    NSRectFill(r);
}

// The selected row is a rounded shape clear of the edges, and what expands a row is a thin chevron.
static BOOL quiet;
static NSInteger (*old_highlight)(NSTableRowView *, SEL);

static NSInteger highlight(NSTableRowView *self, SEL s) {
    return quiet ? NSTableViewSelectionHighlightStyleNone : old_highlight(self, s);
}

// Darling's table draws the views of a row, all of them however little has to be drawn, and then they are drawn once
// more as the subviews that they are. So text looked bold, and bolder each time something next to it changed. Now the
// table only makes them.
static BOOL making;
static void (*old_displayRect)(NSView *, SEL, NSRect);

// And where several parts of a window change at once, views between them were drawn over themselves: they lie in the
// box around the parts, but in none of them, so nothing under them was painted first. What counts is all that was
// painted under a view, not only what its superview was asked for: that one can have few parts of its own while the
// window's background was painted anew behind all of it (half the texts of the sheet for a new profile were gone). A
// view that is being drawn with its subviews; the places are the window's
struct level {
    NSView *view;
    struct level *under;
    NSRect *painted;
    NSInteger n;
    BOOL known;
};
static struct level *level;

// Asked for with the first subview: a view keeps its answer until it draws, so one that was left out once stayed away
static void know(struct level *l) {
    if (l->known) return;
    l->known = YES;
    BOOL alone = !l->under || l->view.layer, opaque = l->view.isOpaque;
    const NSRect *parts = NULL;
    NSInteger n = 0, below = 0;
    if (!alone) {
        know(l->under);
        below = l->under->n;
        if (!l->under->painted) return;
    }
    if (alone || opaque) [l->view getRectsBeingDrawn:&parts count:&n];
    if ((alone || opaque) && !parts) return;
    l->painted = malloc(sizeof(NSRect) * (n + below + 1));
    if (below) memcpy(l->painted, l->under->painted, sizeof(NSRect) * below);
    for (NSInteger i = 0; i < n; i++)
        l->painted[below + i] = [l->view convertRect:parts[i] toView:nil];
    l->n = below + n;
}

static void displayRect(NSView *self, SEL s, NSRect r) {
    if (making && self.superview) return;
    struct level *was = level, now = {self, was && self.superview == was->view ? was : NULL};
    if (now.under && !self.layer && !self.isOpaque) {
        know(was);
        NSRect all = NSZeroRect;
        for (NSInteger i = 0; i < was->n; i++)
            all = NSUnionRect(all, NSIntersectionRect([self convertRect:was->painted[i] fromView:nil], self.bounds));
        if (was->painted) r = NSIntersectionRect(r, all);
    }
    level = &now;
    @try {
        old_displayRect(self, s, r);
    } @finally {
        level = was;
        free(now.painted);
    }
}

static void (*theirRow)(NSTableView *, SEL, NSInteger, NSRect);

static void old_drawRow(NSTableView *self, SEL s, NSInteger row, NSRect clip) {
    making = YES;
    @try {
        theirRow(self, s, row, clip);
    } @finally {
        making = NO;
    }
}

static void drawRow(NSTableView *self, SEL s, NSInteger row, NSRect clip) {
    NSTableRowView *v = quiet ? nil : [self rowViewAtRow:row makeIfNecessary:NO];
    // Has a rounded shape of its own; the table's blue showed at its corners
    if ([v isKindOfClass:objc_getClass("SidebarTableRowView")]) {
        quiet = YES;
        @try {
            old_drawRow(self, s, row, clip);
        } @finally {
            quiet = NO;
        }
        return;
    }
    if (self.style != NSTableViewStyleSourceList || quiet) {
        old_drawRow(self, s, row, clip);
        return;
    }
    if ([self isRowSelected:row]) {
        [v.emphasized ? NSColor.selectedContentBackgroundColor : [NSColor.labelColor colorWithAlphaComponent:0.09]
            setFill];
        [[NSBezierPath
            bezierPathWithRoundedRect:NSInsetRect(NSIntersectionRect([self rectOfRow:row], [self visibleRect]), 9, 0)
                              xRadius:8
                              yRadius:8] fill];
    }
    quiet = YES;
    @try {
        old_drawRow(self, s, row, clip);
    } @finally {
        quiet = NO;
    }
}

static void (*old_drawOutline)(NSOutlineView *, SEL, NSInteger);

static void drawOutline(NSOutlineView *self, SEL s, NSInteger row) {
    if (self.style != NSTableViewStyleSourceList) {
        old_drawOutline(self, s, row);
        return;
    }
    NSRect r = [self frameOfOutlineCellAtRow:row];
    if (NSIsEmptyRect(r)) return;
    id up = [self parentForItem:[self itemAtRow:row]]; // what is in a group is not indented
    BOOL grouped = up && [self.delegate respondsToSelector:@selector(outlineView:isGroupItem:)] &&
                   [self.delegate outlineView:self isGroupItem:up];
    CGFloat x = NSMidX(r) - (grouped ? self.indentationPerLevel : 0), y = NSMidY(r), d = 3.5;
    NSBezierPath *p = [NSBezierPath bezierPath];
    if ([self isItemExpanded:[self itemAtRow:row]]) {
        [p moveToPoint:NSMakePoint(x - d, y - d / 2)];
        [p lineToPoint:NSMakePoint(x, y + d / 2)];
        [p lineToPoint:NSMakePoint(x + d, y - d / 2)];
    } else {
        [p moveToPoint:NSMakePoint(x - d / 2, y - d)];
        [p lineToPoint:NSMakePoint(x + d / 2, y)];
        [p lineToPoint:NSMakePoint(x - d / 2, y + d)];
    }
    p.lineWidth = 1.5;
    p.lineCapStyle = NSRoundLineCapStyle;
    p.lineJoinStyle = NSRoundLineJoinStyle;
    [NSColor.secondaryLabelColor setStroke];
    [p stroke];
}

// The table places the view of a cell, also one that asked for constraints only: those say nothing of its place in
// the row, and without one the solver made it as wide as nothing ("Recently Saved" in the sidebar was blank). Not in
// an outline: Darling's frames for its cells are too wide there.
static NSView *(*old_cellView)(NSTableView *, SEL, NSInteger, NSInteger, BOOL);

static NSView *cellView(NSTableView *self, SEL s, NSInteger column, NSInteger row, BOOL make) {
    NSView *v = old_cellView(self, s, column, row, make);
    if (v && ![self isKindOfClass:[NSOutlineView class]] && !v.translatesAutoresizingMaskIntoConstraints &&
        [v.superview isKindOfClass:[NSTableRowView class]]) {
        v.translatesAutoresizingMaskIntoConstraints = YES;
        v = old_cellView(self, s, column, row, make);
    }
    return v;
}

// A press on a cell's own text and pictures is the row's. What lies in a list inside the cell is that list's: the
// tiles below "Recently Saved" could not be pressed.
static NSView *(*old_cellHit)(NSView *, SEL, NSPoint), *(*plainHit)(NSView *, SEL, NSPoint);

static NSView *cellHit(NSView *self, SEL s, NSPoint p) {
    NSView *hit = old_cellHit(self, s, p);
    if (hit) return hit;
    hit = plainHit(self, s, p);
    NSScrollView *list = hit.enclosingScrollView;
    return list && [list isDescendantOf:self] ? hit : nil;
}

// Darling keeps the views of rows by number, also when rows come in or go away before them: then a row showed what
// belonged to another ("untitled folder 0" in place of "Favorites"). They are made anew.
@interface NSTableView (Kept)
- (void)_recycleAllCellViews;
@end
static void (*old_inserted)(NSTableView *, SEL, NSIndexSet *, NSUInteger),
    (*old_removed)(NSTableView *, SEL, NSIndexSet *, NSUInteger),
    (*old_moved)(NSTableView *, SEL, NSInteger, NSInteger);

static void inserted(NSTableView *self, SEL s, NSIndexSet *rows, NSUInteger how) {
    if (rows.count) [self _recycleAllCellViews];
    old_inserted(self, s, rows, how);
}

static void removed(NSTableView *self, SEL s, NSIndexSet *rows, NSUInteger how) {
    if (rows.count) [self _recycleAllCellViews];
    old_removed(self, s, rows, how);
}

static void moved(NSTableView *self, SEL s, NSInteger from, NSInteger to) {
    if (from != to) [self _recycleAllCellViews];
    old_moved(self, s, from, to);
}

// What scrolls ends at the edge of its list. Darling's layers let it go on, and only a neighbour that lies over it
// hid that: the tiles in the sidebar covered the line beside it.
static CALayer *cutLayer(NSClipView *self, SEL s) {
    struct objc_super up = {self, [NSView class]};
    CALayer *l = ((CALayer * (*)(struct objc_super *, SEL)) objc_msgSendSuper)(&up, s);
    l.masksToBounds = YES;
    return l;
}

// Darling's outline goes on with the selection it asked for after that one was replaced and freed
// (expandItem:expandChildren:): Safari sometimes ended at its start when the sidebar had been left open.
static NSIndexSet *(*old_selected)(NSTableView *, SEL);

static NSIndexSet *selected(NSTableView *self, SEL s) { return [[old_selected(self, s) retain] autorelease]; }

// A press in a list gives the list the focus, also when it hits a view in a row: Darling asks only the view that was
// hit. Without it a click on a folder in the sidebar did nothing, as its action goes to who has the focus.
static void (*old_press)(NSTableView *, SEL, NSEvent *);

static void press(NSTableView *self, SEL s, NSEvent *e) {
    NSWindow *w = self.window;
    NSResponder *now = w.firstResponder;
    if (w.isKeyWindow && self.acceptsFirstResponder &&
        !([now isKindOfClass:[NSView class]] && [(NSView *)now isDescendantOf:self]))
        [w makeFirstResponder:self];
    old_press(self, s, e);
}

__attribute__((constructor)) static void install(void) {
    plainHit = (void *)class_getMethodImplementation([NSView class], @selector(hitTest:));
    REPLACE("NSTableCellView", "hitTest:", cellHit);
    REPLACE("NSTableView", "_cellViewAtColumn:row:make:", cellView);
    class_addMethod([NSClipView class], @selector(makeBackingLayer), (IMP)cutLayer, "@@:");
    REPLACE("NSTableView", "selectedRowIndexes", selected);
    REPLACE("NSTableView", "mouseDown:", press);
    REPLACE("NSTableView", "insertRowsAtIndexes:withAnimation:", inserted);
    REPLACE("NSTableView", "removeRowsAtIndexes:withAnimation:", removed);
    REPLACE("NSTableView", "moveRowAtIndex:toIndex:", moved);
    REPLACE("NSTableView", "style", style);
    REPLACE("NSTableView", "reloadData", reload);
    REPLACE("NSTableView", "drawBackgroundInClipRect:", ground);
    REPLACE("NSTableRowView", "selectionHighlightStyle", highlight);
    Method m = class_getInstanceMethod(NSTableView.class, @selector(drawRow:clipRect:));
    if (m) theirRow = (void *)method_setImplementation(m, (IMP)drawRow);
    REPLACE("NSView", "displayRectIgnoringOpacity:", displayRect);
    REPLACE("NSOutlineView", "_drawOutlineCellAtRow:", drawOutline);
}
