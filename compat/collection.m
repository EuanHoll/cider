// NSCollectionView: changes to the data show at once (no animation), and views by index path.
// NSStackView: constraints of a hidden arranged view, which has no superview meanwhile, wait until it is shown.
#import "sow.h"
#define REPLACE(c, s, f) do { Method m = class_getInstanceMethod(objc_getClass(c), sel_registerName(s)); if (m) old_##f = (void *)method_setImplementation(m, (IMP)f); } while (0)

@interface NSCollectionView (SOWPrivate)
- (NSArray *)subviews;
@end
static const void *Batch = &Batch, *Waiting = &Waiting;

@implementation NSCollectionView (SOWChanges)
// Items are asked for anew after every change; the selection stays where the paths still exist.
- (void)sow_changed {
    if (objc_getAssociatedObject(self, Batch)) return;
    NSSet *selected = self.selectionIndexPaths; [self reloadData];
    NSMutableSet *left = [NSMutableSet set]; NSInteger sections = self.numberOfSections;
    for (NSIndexPath *p in selected) if (p.section < sections && p.item < [self numberOfItemsInSection:p.section]) [left addObject:p];
    if (left.count) self.selectionIndexPaths = left;
}
- (void)performBatchUpdates:(void (^)(void))updates completionHandler:(void (^)(BOOL))done {
    id outer = objc_getAssociatedObject(self, Batch);
    objc_setAssociatedObject(self, Batch, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (updates) updates();
    objc_setAssociatedObject(self, Batch, outer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self sow_changed];
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(YES); });
}
- (void)insertItemsAtIndexPaths:(NSSet *)p { [self sow_changed]; }
- (void)deleteItemsAtIndexPaths:(NSSet *)p { [self sow_changed]; }
- (void)reloadItemsAtIndexPaths:(NSSet *)p { [self sow_changed]; }
- (void)moveItemAtIndexPath:(NSIndexPath *)a toIndexPath:(NSIndexPath *)b { [self sow_changed]; }
- (void)insertSections:(NSIndexSet *)s { [self sow_changed]; }
- (void)deleteSections:(NSIndexSet *)s { [self sow_changed]; }
- (void)reloadSections:(NSIndexSet *)s { [self sow_changed]; }
- (void)moveSection:(NSInteger)a toSection:(NSInteger)b { [self sow_changed]; }

// What is shown is found by the frame that the layout gave it.
- (NSView *)supplementaryViewForElementKind:(NSString *)kind atIndexPath:(NSIndexPath *)path {
    NSCollectionViewLayoutAttributes *a = path ? [self.collectionViewLayout layoutAttributesForSupplementaryViewOfKind:kind atIndexPath:path] : nil;
    if (!a) return nil;
    NSMutableSet *items = [NSMutableSet set]; for (NSCollectionViewItem *i in self.visibleItems) [items addObject:i.view];
    for (NSView *v in self.subviews) if (![items containsObject:v] && v != self.backgroundView && NSEqualRects(v.frame, a.frame)) return v;
    return nil;
}
- (NSArray *)visibleSupplementaryViewsOfKind:(NSString *)kind {
    NSMutableArray *found = [NSMutableArray array];
    for (NSIndexPath *p in [self indexPathsForVisibleSupplementaryElementsOfKind:kind]) { NSView *v = [self supplementaryViewForElementKind:kind atIndexPath:p]; if (v) [found addObject:v]; }
    return found;
}
- (NSSet *)indexPathsForVisibleSupplementaryElementsOfKind:(NSString *)kind {
    NSMutableSet *found = [NSMutableSet set];
    for (NSCollectionViewLayoutAttributes *a in [self.collectionViewLayout layoutAttributesForElementsInRect:self.visibleRect])
        if (a.representedElementCategory == NSCollectionElementCategorySupplementaryView && [a.representedElementKind isEqual:kind] && a.indexPath) [found addObject:a.indexPath];
    return found;
}
@end

// Constraints do not keep their items alive: one that is switched off, or that waited, may name views that are gone.
static BOOL away(id v) { return [v isKindOfClass:[NSView class]] && ![v superview] && objc_getAssociatedObject(v, Waiting) && [v isHidden]; }
static void hold(id v, NSLayoutConstraint *c) {
    [(NSMutableArray *)objc_getAssociatedObject(v, Waiting) addObject:c]; objc_setAssociatedObject(c, Waiting, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static void (*old_setActive)(NSLayoutConstraint *, SEL, BOOL);
static void setActive(NSLayoutConstraint *self, SEL s, BOOL on) {
    if (!on) objc_setAssociatedObject(self, Waiting, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    else if (self.secondItem) { id v = away(self.firstItem) ? self.firstItem : away(self.secondItem) ? self.secondItem : nil; 
        id o = v == self.firstItem ? self.secondItem : self.firstItem; if (v && !([o isKindOfClass:[NSView class]] && [o isDescendantOf:v])) { hold(v, self); return; } } // what is inside it goes along with it
    old_setActive(self, s, on);
}
static void (*old_attach)(NSStackView *, SEL);
static void attach(NSStackView *self, SEL s) {
    for (NSView *v in self.views) if (v.superview == self && v.hidden && self.detachesHiddenViews) { // keep what taking it out drops
        objc_setAssociatedObject(v, Waiting, [NSMutableArray array], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        for (NSView *a = self; a; a = a.superview) for (NSLayoutConstraint *c in a.constraints)
            if ((c.firstItem == v || c.secondItem == v) && [c class] == [NSLayoutConstraint class]) hold(v, c);
    }
    old_attach(self, s);
    for (NSView *v in self.views) if (v.superview == self && objc_getAssociatedObject(v, Waiting)) {
        NSArray *w = [[objc_getAssociatedObject(v, Waiting) retain] autorelease];
        objc_setAssociatedObject(v, Waiting, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSHashTable *near = [NSHashTable hashTableWithOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
        for (NSView *a = self; a; a = a.superview) { [near addObject:a]; for (NSView *b in a.subviews) [near addObject:b]; for (id g in a.layoutGuides) [near addObject:g]; }
        for (NSLayoutConstraint *c in w) if (objc_getAssociatedObject(c, Waiting)) {
            objc_setAssociatedObject(c, Waiting, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if ([near containsObject:c.firstItem] && [near containsObject:c.secondItem]) c.active = YES;
        }
    }
}
static void (*old_insert)(NSStackView *, SEL, NSView *, NSUInteger, NSInteger);
static void insert(NSStackView *self, SEL s, NSView *v, NSUInteger i, NSInteger g) {
    if (v.hidden && self.detachesHiddenViews && !objc_getAssociatedObject(v, Waiting)) objc_setAssociatedObject(v, Waiting, [NSMutableArray array], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    old_insert(self, s, v, i, g);
}

__attribute__((constructor)) static void SOWInstallCollection(void) {
    REPLACE("NSLayoutConstraint", "setActive:", setActive);
    REPLACE("NSStackView", "_updateAttachment", attach);
    REPLACE("NSStackView", "insertView:atIndex:inGravity:", insert);
}
