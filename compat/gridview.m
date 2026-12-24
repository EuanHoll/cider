// NSGridView: rows and columns of views, laid out with Auto Layout. Darling declares the classes but they do nothing.
// API as documented; the nib keys (NSGrid_...) are the ones tools/nibdump.py shows in Safari's settings panes.
#import "sow.h"
#import <AppKit/NSGridView.h>
#import <AppKit/NSLayoutGuide.h>
#import <AppKit/NSLayoutAnchor.h>
#include <float.h>

// Placements share numbers for both directions: leading/top, trailing/bottom.
enum { Inherited, None, Leading, Trailing, Center, Fill };

enum { AlignInherited, AlignNone, AlignFirstBaseline, AlignLastBaseline };

#define SIZE_FOR_CONTENT ((CGFloat)FLT_MIN)

@interface NSGridCell (Compat)
@property (retain) NSView *contentView;
@property (assign) NSGridRow *row;
@property (assign) NSGridColumn *column;
@property (assign) NSGridCell *mergeHead;
@property NSInteger xPlacement, yPlacement, rowAlignment;
@property (copy) NSArray *customPlacementConstraints;
@end

@interface NSGridRow (Compat)
@property (assign) NSGridView *gridView;
@property (retain) NSMutableArray *cells;
@property NSInteger yPlacement, rowAlignment;
@property CGFloat height, topPadding, bottomPadding;
@property (getter=isHidden) BOOL hidden;
@end

@interface NSGridColumn (Compat)
@property (assign) NSGridView *gridView;
@property NSInteger xPlacement;
@property CGFloat width, leadingPadding, trailingPadding;
@property (getter=isHidden) BOOL hidden;
@end

@interface NSGridView (Compat)
@property (retain) NSMutableArray *sowRows, *sowColumns, *sowBuilt;
@property NSInteger xPlacement, yPlacement, rowAlignment;
@property CGFloat rowSpacing, columnSpacing;
- (void)sowChanged;
@end

// A stored property that lays the grid out again when it changes. Owners are not retained: the grid owns them.
#define WEAK(type, get, set)                                                                             \
    -(type)get {                                                                                         \
        return [objc_getAssociatedObject(self, @selector(get)) nonretainedObjectValue];                  \
    }                                                                                                    \
    -(void)set : (type)v {                                                                               \
        objc_setAssociatedObject(self, @selector(get), v ? [NSValue valueWithNonretainedObject:v] : nil, \
                                 OBJC_ASSOCIATION_RETAIN);                                               \
    }
#define INTEGER(get, set, grid)                                                        \
    -(NSInteger)get {                                                                  \
        return [objc_getAssociatedObject(self, @selector(get)) integerValue];          \
    }                                                                                  \
    -(void)set : (NSInteger)v {                                                        \
        objc_setAssociatedObject(self, @selector(get), @(v), OBJC_ASSOCIATION_RETAIN); \
        [grid sowChanged];                                                             \
    }
#define NUMBER(get, set, initial, grid)                                                \
    -(CGFloat)get {                                                                    \
        NSNumber *n = objc_getAssociatedObject(self, @selector(get));                  \
        return n ? n.doubleValue : (initial);                                          \
    }                                                                                  \
    -(void)set : (CGFloat)v {                                                          \
        objc_setAssociatedObject(self, @selector(get), @(v), OBJC_ASSOCIATION_RETAIN); \
        [grid sowChanged];                                                             \
    }
#define HIDDEN(grid)                                                                        \
    -(BOOL)isHidden {                                                                       \
        return [objc_getAssociatedObject(self, @selector(isHidden)) boolValue];             \
    }                                                                                       \
    -(void)setHidden : (BOOL)v {                                                            \
        objc_setAssociatedObject(self, @selector(isHidden), @(v), OBJC_ASSOCIATION_RETAIN); \
        [grid sowChanged];                                                                  \
    }

static CGFloat decodeSize(NSCoder *c, NSString *key) {
    CGFloat v = [c decodeDoubleForKey:key];
    return v < 1e-30 ? SIZE_FOR_CONTENT : v;
}

@implementation NSGridCell (Compat)

WEAK(NSGridRow *, row, setRow)
WEAK(NSGridColumn *, column, setColumn)
WEAK(NSGridCell *, mergeHead, setMergeHead)
INTEGER(xPlacement, setXPlacement, self.row.gridView)
INTEGER(yPlacement, setYPlacement, self.row.gridView)
INTEGER(rowAlignment, setRowAlignment, self.row.gridView)

+ (NSView *)emptyContentView {
    static NSView *v;
    if (!v) v = [NSView new];
    return v;
}

- (NSView *)contentView {
    return objc_getAssociatedObject(self, @selector(contentView));
}

- (void)setContentView:(NSView *)v {
    if (v == [NSGridCell emptyContentView]) v = nil;
    NSView *old = self.contentView;
    if (v == old) return;
    [[old retain] autorelease];
    objc_setAssociatedObject(self, @selector(contentView), v, OBJC_ASSOCIATION_RETAIN);
    NSGridView *g = self.row.gridView;
    if (old.superview == g) [old removeFromSuperview];
    if (v && g) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        if (v.superview != g) [g addSubview:v];
    }
    [g sowChanged];
}

- (NSArray *)customPlacementConstraints {
    return objc_getAssociatedObject(self, @selector(customPlacementConstraints)) ?: @[];
}

- (void)setCustomPlacementConstraints:(NSArray *)a {
    [NSLayoutConstraint deactivateConstraints:self.customPlacementConstraints];
    objc_setAssociatedObject(self, @selector(customPlacementConstraints), a, OBJC_ASSOCIATION_COPY);
    [self.row.gridView sowChanged];
}

- (id)initWithCoder:(NSCoder *)c {
    if (!(self = [super init])) return nil;
    self.row = [c decodeObjectForKey:@"NSGrid_owningRow"];
    self.column = [c decodeObjectForKey:@"NSGrid_owningColumn"];
    self.mergeHead = [c decodeObjectForKey:@"NSGrid_mergeHead"];
    self.xPlacement = [c decodeIntegerForKey:@"NSGrid_xPlacement"];
    self.yPlacement = [c decodeIntegerForKey:@"NSGrid_yPlacement"];
    self.rowAlignment = [c decodeIntegerForKey:@"NSGrid_alignment"];
    objc_setAssociatedObject(self, @selector(contentView), [c decodeObjectForKey:@"NSGrid_content"],
                             OBJC_ASSOCIATION_RETAIN);
    return self;
}

@end

@implementation NSGridRow (Compat)

WEAK(NSGridView *, gridView, setGridView)
SOW_OBJECT(cells, setCells)
HIDDEN(self.gridView)
INTEGER(yPlacement, setYPlacement, self.gridView)
INTEGER(rowAlignment, setRowAlignment, self.gridView)
NUMBER(height, setHeight, SIZE_FOR_CONTENT, self.gridView)
NUMBER(topPadding, setTopPadding, 0, self.gridView)
NUMBER(bottomPadding, setBottomPadding, 0, self.gridView)

- (NSInteger)numberOfCells {
    return self.cells.count;
}

- (NSGridCell *)cellAtIndex:(NSInteger)i {
    return self.cells[i];
}

- (void)mergeCellsInRange:(NSRange)r {
    if (!r.length) return;
    NSGridCell *head = self.cells[r.location];
    for (NSUInteger i = r.location + 1; i < NSMaxRange(r); i++) {
        NSGridCell *c = self.cells[i];
        if (!head.contentView && c.contentView) {
            NSView *v = [c.contentView retain];
            c.contentView = nil;
            head.contentView = v;
            [v release];
        }
        c.contentView = nil;
        c.mergeHead = head;
    }
    [self.gridView sowChanged];
}

- (id)initWithCoder:(NSCoder *)c {
    if (!(self = [super init])) return nil;
    self.gridView = [c decodeObjectForKey:@"NSGrid_owningGrid"];
    self.yPlacement = [c decodeIntegerForKey:@"NSGrid_yPlacement"];
    self.rowAlignment = [c decodeIntegerForKey:@"NSGrid_alignment"];
    self.height = decodeSize(c, @"NSGrid_height");
    self.topPadding = [c decodeDoubleForKey:@"NSGrid_topPadding"];
    self.bottomPadding = [c decodeDoubleForKey:@"NSGrid_bottomPadding"];
    self.hidden = [c decodeBoolForKey:@"NSGrid_hidden"];
    self.cells = [[[c decodeObjectForKey:@"NSGrid_cells"] mutableCopy] autorelease];
    return self;
}

@end

@implementation NSGridColumn (Compat)

WEAK(NSGridView *, gridView, setGridView)
HIDDEN(self.gridView)
INTEGER(xPlacement, setXPlacement, self.gridView)
NUMBER(width, setWidth, SIZE_FOR_CONTENT, self.gridView)
NUMBER(leadingPadding, setLeadingPadding, 0, self.gridView)
NUMBER(trailingPadding, setTrailingPadding, 0, self.gridView)

- (NSInteger)numberOfCells {
    return self.gridView.sowRows.count;
}

- (NSGridCell *)cellAtIndex:(NSInteger)i {
    return ((NSGridRow *)self.gridView.sowRows[i]).cells[[self.gridView.sowColumns indexOfObjectIdenticalTo:self]];
}

- (void)mergeCellsInRange:(NSRange)r {
    [(id)self.gridView
        mergeCellsInHorizontalRange:NSMakeRange([self.gridView.sowColumns indexOfObjectIdenticalTo:self], 1)
                      verticalRange:r];
}

- (id)initWithCoder:(NSCoder *)c {
    if (!(self = [super init])) return nil;
    self.gridView = [c decodeObjectForKey:@"NSGrid_owningGrid"];
    self.xPlacement = [c decodeIntegerForKey:@"NSGrid_xPlacement"];
    self.width = decodeSize(c, @"NSGrid_width");
    self.leadingPadding = [c decodeDoubleForKey:@"NSGrid_leadingPadding"];
    self.trailingPadding = [c decodeDoubleForKey:@"NSGrid_trailingPadding"];
    self.hidden = [c decodeBoolForKey:@"NSGrid_hidden"];
    return self;
}

@end

@implementation NSGridView (Compat)

SOW_OBJECT(sowRows, setSowRows)
SOW_OBJECT(sowColumns, setSowColumns)
SOW_OBJECT(sowBuilt, setSowBuilt)
INTEGER(xPlacement, setXPlacement, self)
INTEGER(yPlacement, setYPlacement, self)
INTEGER(rowAlignment, setRowAlignment, self)
NUMBER(rowSpacing, setRowSpacing, 6, self)
NUMBER(columnSpacing, setColumnSpacing, 6, self)

- (id)initWithFrame:(NSRect)f {
    if (!(self = [super initWithFrame:f])) return nil;
    self.sowRows = [NSMutableArray array];
    self.sowColumns = [NSMutableArray array];
    self.xPlacement = Leading;
    self.yPlacement = Leading;
    self.rowAlignment = AlignNone;
    return self;
}

- (id)initWithCoder:(NSCoder *)c {
    if (!(self = [super initWithCoder:c])) return nil;
    self.sowRows = [[[c decodeObjectForKey:@"NSGrid_rows"] mutableCopy] autorelease] ?: [NSMutableArray array];
    self.sowColumns = [[[c decodeObjectForKey:@"NSGrid_columns"] mutableCopy] autorelease] ?: [NSMutableArray array];
    self.xPlacement = [c decodeIntegerForKey:@"NSGrid_xPlacement"];
    self.yPlacement = [c decodeIntegerForKey:@"NSGrid_yPlacement"];
    self.rowAlignment = [c decodeIntegerForKey:@"NSGrid_alignment"];
    self.rowSpacing = [c decodeDoubleForKey:@"NSGrid_rowSpacing"];
    self.columnSpacing = [c decodeDoubleForKey:@"NSGrid_columnSpacing"];
    return self;
}

+ (id)gridViewWithNumberOfColumns:(NSInteger)columns rows:(NSInteger)rows {
    NSGridView *g = [[[self alloc] initWithFrame:NSZeroRect] autorelease];
    for (NSInteger i = 0; i < columns; i++)
        [g addColumnWithViews:@[]];
    for (NSInteger i = 0; i < rows; i++)
        [g addRowWithViews:@[]];
    return g;
}

+ (id)gridViewWithViews:(NSArray *)rows {
    NSGridView *g = [[[self alloc] initWithFrame:NSZeroRect] autorelease];
    for (NSArray *r in rows)
        [g addRowWithViews:r];
    return g;
}

- (NSInteger)numberOfRows {
    return self.sowRows.count;
}

- (NSInteger)numberOfColumns {
    return self.sowColumns.count;
}

- (NSGridRow *)rowAtIndex:(NSInteger)i {
    return self.sowRows[i];
}

- (NSGridColumn *)columnAtIndex:(NSInteger)i {
    return self.sowColumns[i];
}

- (NSInteger)indexOfRow:(NSGridRow *)r {
    return [self.sowRows indexOfObjectIdenticalTo:r];
}

- (NSInteger)indexOfColumn:(NSGridColumn *)c {
    return [self.sowColumns indexOfObjectIdenticalTo:c];
}

- (NSGridCell *)cellAtColumnIndex:(NSInteger)c rowIndex:(NSInteger)r {
    return ((NSGridRow *)self.sowRows[r]).cells[c];
}

- (NSGridCell *)cellForView:(NSView *)view {
    for (; view && view != self; view = view.superview) {
        for (NSGridRow *r in self.sowRows) {
            for (NSGridCell *c in r.cells)
                if (c.contentView == view) return c;
        }
    }
    return nil;
}

static NSGridCell *newCell(NSGridRow *r, NSGridColumn *c) {
    NSGridCell *cell = [[[NSGridCell alloc] init] autorelease];
    cell.row = r;
    cell.column = c;
    return cell;
}

- (NSGridRow *)insertRowAtIndex:(NSInteger)index withViews:(NSArray *)views {
    while (self.sowColumns.count < views.count)
        [self addColumnWithViews:@[]];
    NSGridRow *r = [[[NSGridRow alloc] init] autorelease];
    r.gridView = self;
    r.cells = [NSMutableArray array];
    for (NSGridColumn *c in self.sowColumns)
        [r.cells addObject:newCell(r, c)];
    [self.sowRows insertObject:r atIndex:index];
    for (NSUInteger i = 0; i < views.count; i++)
        ((NSGridCell *)r.cells[i]).contentView = views[i];
    [self sowChanged];
    return r;
}

- (NSGridRow *)addRowWithViews:(NSArray *)views {
    return [self insertRowAtIndex:self.sowRows.count withViews:views];
}

- (void)moveRowAtIndex:(NSInteger)from toIndex:(NSInteger)to {
    NSGridRow *r = [self.sowRows[from] retain];
    [self.sowRows removeObjectAtIndex:from];
    [self.sowRows insertObject:r atIndex:to];
    [r release];
    [self sowChanged];
}

- (void)removeRowAtIndex:(NSInteger)i {
    for (NSGridCell *c in ((NSGridRow *)self.sowRows[i]).cells)
        c.contentView = nil;
    [self.sowRows removeObjectAtIndex:i];
    [self sowChanged];
}

- (NSGridColumn *)insertColumnAtIndex:(NSInteger)index withViews:(NSArray *)views {
    NSGridColumn *c = [[[NSGridColumn alloc] init] autorelease];
    c.gridView = self;
    [self.sowColumns insertObject:c atIndex:index];
    for (NSGridRow *r in self.sowRows)
        [r.cells insertObject:newCell(r, c) atIndex:index];
    while (self.sowRows.count < views.count)
        [self addRowWithViews:@[]];
    for (NSUInteger i = 0; i < views.count; i++)
        [self cellAtColumnIndex:index rowIndex:i].contentView = views[i];
    [self sowChanged];
    return c;
}

- (NSGridColumn *)addColumnWithViews:(NSArray *)views {
    return [self insertColumnAtIndex:self.sowColumns.count withViews:views];
}

- (void)moveColumnAtIndex:(NSInteger)from toIndex:(NSInteger)to {
    for (NSMutableArray *a in
         [@[ self.sowColumns ] arrayByAddingObjectsFromArray:[self.sowRows valueForKey:@"cells"]]) {
        id o = [a[from] retain];
        [a removeObjectAtIndex:from];
        [a insertObject:o atIndex:to];
        [o release];
    }
    [self sowChanged];
}

- (void)removeColumnAtIndex:(NSInteger)i {
    for (NSGridRow *r in self.sowRows) {
        ((NSGridCell *)r.cells[i]).contentView = nil;
        [r.cells removeObjectAtIndex:i];
    }
    [self.sowColumns removeObjectAtIndex:i];
    [self sowChanged];
}

- (void)mergeCellsInHorizontalRange:(NSRange)h verticalRange:(NSRange)v {
    if (!h.length || !v.length) return;
    NSGridCell *head = [self cellAtColumnIndex:h.location rowIndex:v.location];
    for (NSUInteger y = v.location; y < NSMaxRange(v); y++) {
        for (NSUInteger x = h.location; x < NSMaxRange(h); x++) {
            NSGridCell *c = [self cellAtColumnIndex:x rowIndex:y];
            if (c == head) continue;
            c.contentView = nil;
            c.mergeHead = head;
        }
    }
    [self sowChanged];
}

// Layout: a guide for each visible row and column, and constraints between them and the views.
- (void)sowChanged {
    if (self.sowBuilt) {
        [self setNeedsUpdateConstraints:YES];
        [self setNeedsLayout:YES];
    }
}

- (void)setNeedsUpdateConstraints:(BOOL)v {
    if (v) objc_setAssociatedObject(self, @selector(sowChanged), nil, OBJC_ASSOCIATION_RETAIN);
    [super setNeedsUpdateConstraints:v];
}

- (void)updateConstraints {
    if (!objc_getAssociatedObject(self, @selector(sowChanged))) {
        objc_setAssociatedObject(self, @selector(sowChanged), @YES, OBJC_ASSOCIATION_RETAIN);
        [self sowBuild];
    }
    [super updateConstraints];
}

- (void)sowBuild {
    for (id o in self.sowBuilt) {
        if ([o isKindOfClass:[NSLayoutGuide class]])
            [self removeLayoutGuide:o];
        else
            ((NSLayoutConstraint *)o).active = NO;
    }
    NSMutableArray *built = [NSMutableArray array];
    self.sowBuilt = built;
#define ADD(constraint, strength)             \
    do {                                      \
        NSLayoutConstraint *k = (constraint); \
        k.priority = (strength);              \
        k.active = YES;                       \
        [built addObject:k];                  \
    } while (0)
    NSUInteger rows = self.sowRows.count, columns = self.sowColumns.count;
    NSLayoutGuide *across[columns + 1], *down[rows + 1], *last = nil;
    memset(across, 0, sizeof across);
    memset(down, 0, sizeof down);
    for (NSUInteger i = 0; i < columns; i++) {
        NSGridColumn *c = self.sowColumns[i];
        if (c.hidden) continue;
        NSLayoutGuide *g = across[i] = [[NSLayoutGuide new] autorelease];
        [self addLayoutGuide:g];
        [built addObject:g];
        ADD(last ? [g.leadingAnchor constraintEqualToAnchor:last.trailingAnchor constant:self.columnSpacing]
                 : [g.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            1000);
        if (c.width != SIZE_FOR_CONTENT) {
            ADD([g.widthAnchor constraintEqualToConstant:c.width + c.leadingPadding + c.trailingPadding], 1000);
        } else {
            ADD([g.widthAnchor constraintEqualToConstant:0],
                i + 1 < columns ? 60 : 50); // as narrow as the views allow; the last one takes up slack
        }
        last = g;
    }
    if (last) ADD([last.trailingAnchor constraintEqualToAnchor:self.trailingAnchor], 1000);
    last = nil;
    for (NSUInteger i = 0; i < rows; i++) {
        NSGridRow *r = self.sowRows[i];
        if (r.hidden) continue;
        NSLayoutGuide *g = down[i] = [[NSLayoutGuide new] autorelease];
        [self addLayoutGuide:g];
        [built addObject:g];
        ADD(last ? [g.topAnchor constraintEqualToAnchor:last.bottomAnchor constant:self.rowSpacing]
                 : [g.topAnchor constraintEqualToAnchor:self.topAnchor],
            1000);
        // A set height is without the padding
        if (r.height != SIZE_FOR_CONTENT)
            ADD([g.heightAnchor constraintEqualToConstant:r.height + r.topPadding + r.bottomPadding], 1000);
        else
            ADD([g.heightAnchor constraintEqualToConstant:0], i + 1 < rows ? 60 : 50);
        last = g;
    }
    if (last) ADD([last.bottomAnchor constraintEqualToAnchor:self.bottomAnchor], 1000);
    for (NSUInteger y = 0; y < rows; y++) {
        NSGridRow *r = self.sowRows[y];
        NSView *baseline = nil;
        for (NSUInteger x = 0; x < columns; x++) {
            NSGridColumn *c = self.sowColumns[x];
            NSGridCell *cell = r.cells[x];
            NSView *v = cell.contentView;
            // Hiding a row or column hides its views. Show them again only if this did it: the app may hide them too.
            BOOL hide = (r.hidden || c.hidden) && v;
            static char byGrid;
            if (hide && !v.hidden) {
                v.hidden = YES;
                objc_setAssociatedObject(v, &byGrid, @YES, OBJC_ASSOCIATION_RETAIN);
            } else if (!hide && v && objc_getAssociatedObject(v, &byGrid)) {
                v.hidden = NO;
                objc_setAssociatedObject(v, &byGrid, nil, OBJC_ASSOCIATION_RETAIN);
            }
            if (!v || hide || cell.mergeHead) continue;
            v.translatesAutoresizingMaskIntoConstraints = NO;
            if (v.superview != self) [self addSubview:v];
            // A merged cell reaches from its own row and column to the last ones merged into it.
            NSUInteger x2 = x, y2 = y;
            for (NSUInteger j = y; j < rows; j++) {
                for (NSUInteger i = 0; i < columns; i++) {
                    if (across[i] && down[j] && [self cellAtColumnIndex:i rowIndex:j].mergeHead == cell) {
                        x2 = MAX(x2, i);
                        y2 = MAX(y2, j);
                    }
                }
            }
            NSLayoutGuide *left = across[x], *right = across[x2], *top = down[y], *bottom = down[y2];
            CGFloat pl = c.leadingPadding, pr = ((NSGridColumn *)self.sowColumns[x2]).trailingPadding,
                    pt = r.topPadding, pb = ((NSGridRow *)self.sowRows[y2]).bottomPadding;
            NSInteger px = cell.xPlacement ?: c.xPlacement ?: self.xPlacement, py = cell.yPlacement ?: r.yPlacement ?: self.yPlacement, align = cell.rowAlignment ?: r.rowAlignment ?: self.rowAlignment;
            ADD([v.leadingAnchor constraintGreaterThanOrEqualToAnchor:left.leadingAnchor constant:pl], 1000);
            ADD([v.trailingAnchor constraintLessThanOrEqualToAnchor:right.trailingAnchor constant:-pr], 1000);
            if (px == Leading || px == Fill)
                ADD([v.leadingAnchor constraintEqualToAnchor:left.leadingAnchor constant:pl], 1000);
            if (px == Trailing || px == Fill)
                ADD([v.trailingAnchor constraintEqualToAnchor:right.trailingAnchor constant:-pr], 1000);
            if (px == Center)
                ADD([v.centerXAnchor constraintEqualToAnchor:left.centerXAnchor], left == right ? 1000 : 1);
            ADD([v.topAnchor constraintGreaterThanOrEqualToAnchor:top.topAnchor constant:pt], 1000);
            ADD([v.bottomAnchor constraintLessThanOrEqualToAnchor:bottom.bottomAnchor constant:-pb], 1000);
            if (align == AlignFirstBaseline || align == AlignLastBaseline) {
                NSLayoutYAxisAnchor *mine = align == AlignFirstBaseline ? v.firstBaselineAnchor : v.lastBaselineAnchor;
                if (baseline) {
                    ADD([mine constraintEqualToAnchor:align == AlignFirstBaseline ? baseline.firstBaselineAnchor
                                                                                  : baseline.lastBaselineAnchor],
                        1000);
                } else {
                    baseline = v;
                }
                // Together, as near the top as they go
                ADD([v.topAnchor constraintEqualToAnchor:top.topAnchor constant:pt], 40);
            } else {
                if (py == Leading || py == Fill)
                    ADD([v.topAnchor constraintEqualToAnchor:top.topAnchor constant:pt], 1000);
                if (py == Trailing || py == Fill)
                    ADD([v.bottomAnchor constraintEqualToAnchor:bottom.bottomAnchor constant:-pb], 1000);
                if (py == Center) {
                    ADD([v.centerYAnchor constraintEqualToAnchor:top.centerYAnchor constant:(pt - pb) / 2],
                        top == bottom ? 1000 : 1);
                }
            }
            [NSLayoutConstraint activateConstraints:cell.customPlacementConstraints];
        }
    }
}

@end
