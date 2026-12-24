// NSCollectionView: changes to the data show at once (no animation), and views by index path.
// NSStackView: constraints of a hidden arranged view, which has no superview meanwhile, wait until it is shown.
#import "sow.h"
@interface NSCollectionView (SOWPrivate)
- (NSArray *)subviews;
- (void)_setSelection:(NSSet *)s;
- (void)_setAnchor:(NSIndexPath *)a lead:(NSIndexPath *)l;
- (void)_enqueueItems:(NSDictionary *)items;
@end

@interface NSObject (StartPageLayout)
- (NSIndexPath *)draggedIndexPath;
@end
static const void *Batch = &Batch, *Waiting = &Waiting, *Counts = &Counts;

// What a batch says that happened. Places that leave are those from before it, places that come those after it.
@interface SOWChanges : NSObject {
@public
    NSMutableDictionary *leave, *come, *moved;
    NSMutableIndexSet *leaveSections, *comeSections;
    NSMutableDictionary *movedSections;
    NSMutableSet *anew;
    NSMutableIndexSet *anewSections;
    BOOL any;
}
@end

@implementation SOWChanges

- (id)init {
    if ((self = [super init])) {
        leave = [NSMutableDictionary new];
        come = [NSMutableDictionary new];
        moved = [NSMutableDictionary new];
        movedSections = [NSMutableDictionary new];
        leaveSections = [NSMutableIndexSet new];
        comeSections = [NSMutableIndexSet new];
        anew = [NSMutableSet new];
        anewSections = [NSMutableIndexSet new];
    }
    return self;
}

- (void)dealloc {
    for (id o in @[ leave, come, moved, movedSections, leaveSections, comeSections, anew, anewSections ])
        [o release];
    [super dealloc];
}

@end

static void note(NSMutableDictionary *d, id paths) {
    for (NSIndexPath *p in paths) {
        NSMutableIndexSet *s = d[@(p.section)];
        if (!s) d[@(p.section)] = s = [NSMutableIndexSet indexSet];
        [s addIndex:p.item];
    }
}

// What stays keeps its order and fills the places that nothing new takes. (For an empty range Darling counts them
// all.)
static NSInteger place(NSIndexSet *out, NSIndexSet *in, NSInteger i) {
    if ([out containsIndex:i]) return -1;
    if (i) i -= [out countOfIndexesInRange:NSMakeRange(0, i)];
    for (NSUInteger n = in.count ? in.firstIndex : NSNotFound; n != NSNotFound && n <= i;
         n = [in indexGreaterThanIndex:n])
        i++;
    return i;
}

static NSInteger sectionNow(SOWChanges *c, NSInteger s) {
    NSNumber *to = c->movedSections[@(s)];
    return to ? to.integerValue : place(c->leaveSections, c->comeSections, s);
}

static NSIndexPath *pathNow(SOWChanges *c, NSIndexPath *p) {
    if ([c->anew containsObject:p] || [c->anewSections containsIndex:p.section]) return nil;
    NSIndexPath *to = c->moved[p];
    if (to) return to;
    NSInteger s = sectionNow(c, p.section), i = s < 0 ? -1 : place(c->leave[@(p.section)], c->come[@(s)], p.item);
    return i < 0 ? nil : [NSIndexPath indexPathForItem:i inSection:s];
}

static NSArray *countsOf(NSCollectionView *v) {
    NSMutableArray *a = [NSMutableArray array];
    NSInteger n = v.numberOfSections;
    for (NSInteger i = 0; i < n; i++)
        [a addObject:@([v numberOfItemsInSection:i])];
    return a;
}

static BOOL adds(SOWChanges *c, NSArray *was, NSArray *now) {
    if (now.count != was.count - c->leaveSections.count + c->comeSections.count) return NO;
    for (NSInteger s = 0; s < was.count; s++) {
        NSInteger to = sectionNow(c, s);
        if (to < 0 || [c->anewSections containsIndex:s]) continue;
        if (to >= now.count || [now[to] integerValue] != [was[s] integerValue] - (NSInteger)[c->leave[@(s)] count] +
                                                             (NSInteger)[c->come[@(to)] count])
            return NO;
    }
    return YES;
}

@implementation NSCollectionView (SOWChanges)

// What stays keeps its view, as on a Mac: Safari hides the favourite that is dragged, and icons that are on their way
// go to the view that asked for them.
- (void)sow_reloadKeeping:(NSIndexPath * (^)(NSIndexPath *))now {
    NSMutableDictionary *loaded = nil, *stay = [NSMutableDictionary dictionary];
    object_getInstanceVariable(self, "_loadedItems", (void **)&loaded);
    NSIndexPath *anchor = nil, *lead = nil;
    object_getInstanceVariable(self, "_selectionAnchor", (void **)&anchor);
    object_getInstanceVariable(self, "_selectionLead", (void **)&lead);
    for (NSIndexPath *p in loaded.allKeys) {
        NSIndexPath *to = now(p);
        if (to && !stay[to]) {
            stay[to] = loaded[p];
            [loaded removeObjectForKey:p];
        }
    }
    NSMutableSet *selected = [NSMutableSet set];
    for (NSIndexPath *p in self.selectionIndexPaths) {
        NSIndexPath *to = now(p);
        if (to) [selected addObject:to];
    }
    anchor = anchor ? now(anchor) : nil;
    lead = lead ? now(lead) : nil;
    [self reloadData];
    object_getInstanceVariable(self, "_loadedItems", (void **)&loaded);
    if (loaded)
        [loaded addEntriesFromDictionary:stay];
    else
        [self _enqueueItems:stay];
    [self _setSelection:selected];
    [self _setAnchor:anchor lead:lead];
}

- (void)sow_change:(void (^)(SOWChanges *))note {
    SOWChanges *c = objc_getAssociatedObject(self, Batch), *own = c ? nil : [[SOWChanges new] autorelease];
    note(c ?: own);
    (c ?: own)->any = YES;
    if (own) [self sow_apply:own];
}

- (void)sow_apply:(SOWChanges *)c {
    NSArray *was = objc_getAssociatedObject(self, Counts), *now = countsOf(self);
    BOOL right = was && adds(c, was, now);
    // Only the layout changed
    if (right && !c->any) {
        [self.collectionViewLayout invalidateLayout];
        return;
    }
    [self sow_reloadKeeping:^NSIndexPath *(NSIndexPath *p) {
        if (right) return pathNow(c, p);
        return nil;
    }];
    objc_setAssociatedObject(self, Counts, now, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)performBatchUpdates:(void (^)(void))updates completionHandler:(void (^)(BOOL))done {
    SOWChanges *outer = objc_getAssociatedObject(self, Batch), *c = outer ?: [[SOWChanges new] autorelease];
    objc_setAssociatedObject(self, Batch, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (updates) updates();
    if (!outer) {
        objc_setAssociatedObject(self, Batch, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self sow_apply:c];
    }
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(YES); });
}

- (void)insertItemsAtIndexPaths:(NSSet *)p {
    [self sow_change:^(SOWChanges *c) { note(c->come, p); }];
}

- (void)deleteItemsAtIndexPaths:(NSSet *)p {
    [self sow_change:^(SOWChanges *c) { note(c->leave, p); }];
}

- (void)reloadItemsAtIndexPaths:(NSSet *)p {
    [self sow_change:^(SOWChanges *c) { [c->anew unionSet:p]; }];
}

- (void)moveItemAtIndexPath:(NSIndexPath *)a toIndexPath:(NSIndexPath *)b {
    [self sow_change:^(SOWChanges *c) {
        c->moved[a] = b;
        note(c->leave, @[ a ]);
        note(c->come, @[ b ]);
    }];
}

- (void)insertSections:(NSIndexSet *)s {
    [self sow_change:^(SOWChanges *c) { [c->comeSections addIndexes:s]; }];
}

- (void)deleteSections:(NSIndexSet *)s {
    [self sow_change:^(SOWChanges *c) { [c->leaveSections addIndexes:s]; }];
}

- (void)reloadSections:(NSIndexSet *)s {
    [self sow_change:^(SOWChanges *c) { [c->anewSections addIndexes:s]; }];
}

- (void)moveSection:(NSInteger)a toSection:(NSInteger)b {
    [self sow_change:^(SOWChanges *c) {
        c->movedSections[@(a)] = @(b);
        [c->leaveSections addIndex:a];
        [c->comeSections addIndex:b];
    }];
}

- (void)draggingSession:(NSDraggingSession *)s movedToPoint:(NSPoint)p {
}

// What is shown is found by the frame that the layout gave it.
- (NSView *)supplementaryViewForElementKind:(NSString *)kind atIndexPath:(NSIndexPath *)path {
    NSCollectionViewLayoutAttributes *a =
        path ? [self.collectionViewLayout layoutAttributesForSupplementaryViewOfKind:kind atIndexPath:path] : nil;
    if (!a) return nil;
    NSMutableSet *items = [NSMutableSet set];
    for (NSCollectionViewItem *i in self.visibleItems)
        [items addObject:i.view];
    for (NSView *v in self.subviews)
        if (![items containsObject:v] && v != self.backgroundView && NSEqualRects(v.frame, a.frame)) return v;
    return nil;
}

- (NSArray *)visibleSupplementaryViewsOfKind:(NSString *)kind {
    NSMutableArray *found = [NSMutableArray array];
    for (NSIndexPath *p in [self indexPathsForVisibleSupplementaryElementsOfKind:kind]) {
        NSView *v = [self supplementaryViewForElementKind:kind atIndexPath:p];
        if (v) [found addObject:v];
    }
    return found;
}

- (NSSet *)indexPathsForVisibleSupplementaryElementsOfKind:(NSString *)kind {
    NSMutableSet *found = [NSMutableSet set];
    for (NSCollectionViewLayoutAttributes *a in
         [self.collectionViewLayout layoutAttributesForElementsInRect:self.visibleRect]) {
        if (a.representedElementCategory == NSCollectionElementCategorySupplementaryView &&
            [a.representedElementKind isEqual:kind] && a.indexPath)
            [found addObject:a.indexPath];
    }
    return found;
}

@end

static void (*old_layoutItems)(NSCollectionView *, SEL);

// A list without a colour of its own shows what is behind its scroll view too, as on a Mac: the strip of background
// pictures lay on white. The layout places the views, also those that asked for constraints only (the table's cells
// in sourcelist.m are the same case).
static void placed(NSCollectionView *self) {
    for (NSCollectionViewItem *i in self.visibleItems) {
        NSView *v = i.view;
        if (v.translatesAutoresizingMaskIntoConstraints) continue;
        NSCollectionViewLayoutAttributes *a =
            [self.collectionViewLayout layoutAttributesForItemAtIndexPath:[self indexPathForItem:i]];
        if (a) {
            v.translatesAutoresizingMaskIntoConstraints = YES;
            v.frame = a.frame;
        }
    }
}

static void layoutItems(NSCollectionView *self, SEL s) {
    NSScrollView *around = self.enclosingScrollView;
    NSColor *color = self.backgroundColors.firstObject;
    if (around.documentView == self && around.drawsBackground && color && color.alphaComponent == 0)
        around.drawsBackground = NO;
    old_layoutItems(self, s);
    placed(self);
    if (!objc_getAssociatedObject(self, Batch))
        objc_setAssociatedObject(self, Counts, countsOf(self), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// While a favourite is held after the last one, Safari's layout also has a place for the item after the last. A Mac
// leaves out what isn't there; Darling raised an exception, which ended the drag halfway: the line, the dragged
// picture and half of the items stayed. The layout moves the others to make room and leaves the dragged one where it
// was, below its neighbour: it is not seen meanwhile.
static NSArray *(*old_elements)(NSCollectionViewLayout *, SEL, NSRect);

static NSArray *elements(NSCollectionViewLayout *self, SEL s, NSRect r) {
    NSArray *counts = countsOf(self.collectionView);
    NSIndexPath *dragged = [(id)self draggedIndexPath];
    NSMutableArray *there = [NSMutableArray array];
    for (NSCollectionViewLayoutAttributes *a in old_elements(self, s, r)) {
        NSIndexPath *p = a.representedElementCategory == NSCollectionElementCategoryItem ? a.indexPath : nil;
        if (p && (p.section >= counts.count || p.item >= [counts[p.section] integerValue])) continue;
        if (p && [p isEqual:dragged]) {
            a = [[a copy] autorelease];
            a.hidden = YES;
        }
        [there addObject:a];
    }
    return there;
}

// The line between two items is a view that the data source gives. Safari's gives none: there the others make room.
static void (*old_showDrop)(NSCollectionView *, SEL, NSIndexPath *, NSCollectionViewDropOperation);

static void showDrop(NSCollectionView *self, SEL s, NSIndexPath *p, NSCollectionViewDropOperation how) {
    if (how == NSCollectionViewDropBefore &&
        [(id)self.dataSource isKindOfClass:objc_getClass("NSCollectionViewDiffableDataSource")])
        p = nil;
    old_showDrop(self, s, p, how);
}

// Constraints do not keep their items alive: one that is switched off, or that waited, may name views that are gone.
static BOOL away(id v) {
    return [v isKindOfClass:[NSView class]] && ![v superview] && objc_getAssociatedObject(v, Waiting) && [v isHidden];
}

static void hold(id v, NSLayoutConstraint *c) {
    [(NSMutableArray *)objc_getAssociatedObject(v, Waiting) addObject:c];
    objc_setAssociatedObject(c, Waiting, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void (*old_setActive)(NSLayoutConstraint *, SEL, BOOL);

static void setActive(NSLayoutConstraint *self, SEL s, BOOL on) {
    if (!on) {
        objc_setAssociatedObject(self, Waiting, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (self.secondItem) {
        id v = away(self.firstItem) ? self.firstItem : away(self.secondItem) ? self.secondItem : nil;
        // What is inside it goes along with it
        id o = v == self.firstItem ? self.secondItem : self.firstItem;
        if (v && !([o isKindOfClass:[NSView class]] && [o isDescendantOf:v])) {
            hold(v, self);
            return;
        }
    }
    old_setActive(self, s, on);
}

static void (*old_attach)(NSStackView *, SEL);

static void attach(NSStackView *self, SEL s) {
    // Keep what taking it out drops
    for (NSView *v in self.views) {
        if (v.superview == self && v.hidden && self.detachesHiddenViews) {
            objc_setAssociatedObject(v, Waiting, [NSMutableArray array], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            for (NSView *a = self; a; a = a.superview) {
                for (NSLayoutConstraint *c in a.constraints)
                    if ((c.firstItem == v || c.secondItem == v) && [c class] == [NSLayoutConstraint class]) hold(v, c);
            }
        }
    }
    old_attach(self, s);
    for (NSView *v in self.views) {
        if (v.superview == self && objc_getAssociatedObject(v, Waiting)) {
            NSArray *w = [[objc_getAssociatedObject(v, Waiting) retain] autorelease];
            objc_setAssociatedObject(v, Waiting, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            NSHashTable *near =
                [NSHashTable hashTableWithOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
            for (NSView *a = self; a; a = a.superview) {
                [near addObject:a];
                for (NSView *b in a.subviews)
                    [near addObject:b];
                for (id g in a.layoutGuides)
                    [near addObject:g];
            }
            for (NSLayoutConstraint *c in w) {
                if (objc_getAssociatedObject(c, Waiting)) {
                    objc_setAssociatedObject(c, Waiting, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    if ([near containsObject:c.firstItem] && [near containsObject:c.secondItem]) c.active = YES;
                }
            }
        }
    }
}

static void (*old_insert)(NSStackView *, SEL, NSView *, NSUInteger, NSInteger);

static void insert(NSStackView *self, SEL s, NSView *v, NSUInteger i, NSInteger g) {
    if (v.hidden && self.detachesHiddenViews && !objc_getAssociatedObject(v, Waiting))
        objc_setAssociatedObject(v, Waiting, [NSMutableArray array], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    old_insert(self, s, v, i, g);
}

// Safari's recognizer on a start page item hands the press to the item itself, whose tracking also takes the release.
// On a Mac the window keeps the press from the view meanwhile, because a click recognizer holds presses back;
// delivered again here, it would be tracked for a release that never comes.
@interface NSGestureRecognizer (StartPageItem)
- (id)item;
@end

@interface NSWindow (SOWPress)
- (void)_setMouseDownView:(NSView *)v forButton:(NSInteger)b;
@end
static NSEvent *delivered;
static void (*old_recognize)(NSGestureRecognizer *, SEL, NSEvent *);
static BOOL (*old_withholds)(NSWindow *, SEL, NSEvent *, NSView *);

static void recognize(NSGestureRecognizer *self, SEL s, NSEvent *e) {
    if ([self item] && self.delaysPrimaryMouseButtonEvents) {
        [delivered release];
        delivered = [e retain];
    }
    old_recognize(self, s, e);
}

static BOOL withholds(NSWindow *self, SEL s, NSEvent *e, NSView *v) {
    if (e && e == delivered) {
        [delivered release];
        delivered = nil;
        [self _setMouseDownView:v forButton:0];
        return YES;
    }
    return old_withholds(self, s, e, v);
}

// The tracking takes the release out of the queue. Safari's items open their page in mouseUp:, so a release that
// ended a click (and no drag) goes on its usual way after it.
static NSEvent *tracked;
static NSEvent *(*old_tracking)(NSCollectionView *, SEL);
static void (*old_click)(NSCollectionView *, SEL, NSIndexPath *, BOOL, BOOL, NSEvent *);

static NSEvent *tracking(NSCollectionView *self, SEL s) {
    NSEvent *e = old_tracking(self, s);
    [tracked release];
    return tracked = [e retain];
}

static void click(NSCollectionView *self, SEL s, NSIndexPath *p, BOOL toggle, BOOL extend, NSEvent *down) {
    [tracked release];
    tracked = nil;
    old_click(self, s, p, toggle, extend, down);
    if (tracked.type == NSEventTypeLeftMouseUp) [NSApp postEvent:tracked atStart:YES];
}

__attribute__((constructor)) static void SOWInstallCollection(void) {
    REPLACE("NSCollectionView", "_nextTrackingEvent", tracking);
    REPLACE("NSCollectionView", "_clickItemAtIndexPath:toggle:extend:event:", click);
    REPLACE("ClickGestureRecognizer", "mouseDown:", recognize);
    REPLACE("NSWindow", "_withholdsFirstMouseEvent:fromView:", withholds);
    REPLACE("NSCollectionView", "_layoutItems", layoutItems);
    REPLACE("NSCollectionView", "_showDropAtIndexPath:operation:", showDrop);
    REPLACE("StartPageCollectionViewLayout", "layoutAttributesForElementsInRect:", elements);
    REPLACE("NSLayoutConstraint", "setActive:", setActive);
    REPLACE("NSStackView", "_updateAttachment", attach);
    REPLACE("NSStackView", "insertView:atIndex:inGravity:", insert);
}

// Asked a dozen times for each new tab, and each time Darling wrote to the log that it has none
@implementation NSClickGestureRecognizer (SOWBehavior)

- (void)setBehavior:(NSInteger)b {
}

@end
