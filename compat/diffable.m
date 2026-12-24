// NSCollectionViewDiffableDataSource as Objective-C code uses it: a collection view filled from a snapshot of
// identifiers. Nothing is animated.
#import "sow.h"

typedef NSCollectionViewItem * (^ItemProvider)(NSCollectionView *, NSIndexPath *, id);
typedef NSView * (^SupplementaryProvider)(NSCollectionView *, NSString *, NSIndexPath *);

@interface NSDiffableDataSourceSnapshot (Known)
- (NSArray *)sectionIdentifiers;
- (NSArray *)itemIdentifiersInSectionWithIdentifier:(id)s;
- (NSInteger)numberOfSections;
- (NSInteger)numberOfItemsInSection:(id)s;
- (id)sectionIdentifierForSectionContainingItemIdentifier:(id)i;
- (NSInteger)indexOfSectionIdentifier:(id)s;
@end

@interface NSCollectionViewDiffableDataSource : NSObject
@end

@interface NSObject (Snapshot)
- (NSArray *)reloadedItemIdentifiers;
- (NSArray *)reloadedSectionIdentifiers;
- (void)appendSectionsWithIdentifiers:(NSArray *)s;
- (void)appendItemsWithIdentifiers:(NSArray *)i intoSectionWithIdentifier:(id)s;
@end

// collection.m
@interface NSCollectionView (Keeping)
- (void)sow_reloadKeeping:(NSIndexPath * (^)(NSIndexPath *))now;
@end

// The same without what had to be loaded anew, which is only asked once.
static id plain(NSDiffableDataSourceSnapshot *s) {
    if (![(id)s reloadedItemIdentifiers].count && ![(id)s reloadedSectionIdentifiers].count)
        return [[s copy] autorelease];
    id p = [[NSDiffableDataSourceSnapshot new] autorelease];
    [p appendSectionsWithIdentifiers:[s sectionIdentifiers]];
    for (id n in [s sectionIdentifiers])
        [p appendItemsWithIdentifiers:[s itemIdentifiersInSectionWithIdentifier:n] intoSectionWithIdentifier:n];
    return p;
}

@implementation NSCollectionViewDiffableDataSource (Compat)

SOW_OBJECT(sowItems, setSowItems)
SOW_OBJECT(sowSnapshot, setSowSnapshot)

- (id)supplementaryViewProvider {
    return objc_getAssociatedObject(self, @selector(supplementaryViewProvider));
}

- (void)setSupplementaryViewProvider:(id)p {
    objc_setAssociatedObject(self, @selector(supplementaryViewProvider), p, OBJC_ASSOCIATION_COPY);
}

- (NSCollectionView *)sowView {
    return [objc_getAssociatedObject(self, @selector(sowView)) nonretainedObjectValue];
}

- (id)initWithCollectionView:(NSCollectionView *)view itemProvider:(ItemProvider)provider {
    if (!(self = [super init])) return nil;
    self.sowItems = [[provider copy] autorelease];
    self.sowSnapshot = [[NSDiffableDataSourceSnapshot new] autorelease];
    objc_setAssociatedObject(self, @selector(sowView), [NSValue valueWithNonretainedObject:view],
                             OBJC_ASSOCIATION_RETAIN);
    view.dataSource = (id)self;
    return self;
}

- (id)snapshot {
    return [[self.sowSnapshot copy] autorelease];
}

- (void)applySnapshot:(id)snapshot animatingDifferences:(BOOL)animate completion:(void (^)(void))done {
    NSArray *anew = [snapshot reloadedItemIdentifiers], *sections = [snapshot reloadedSectionIdentifiers];
    id was = [[self.sowSnapshot retain] autorelease];
    NSCollectionView *v = self.sowView;
    if ((id)v.dataSource != self) {
        self.sowSnapshot = plain(snapshot);
    } else {
        NSMutableDictionary *now = [NSMutableDictionary dictionary];
        NSArray *names = [was sectionIdentifiers];
        self.sowSnapshot = plain(snapshot);
        for (NSUInteger s = 0; s < names.count; s++) {
            NSArray *items =
                [sections containsObject:names[s]] ? nil : [was itemIdentifiersInSectionWithIdentifier:names[s]];
            NSUInteger i = 0;
            for (id item in items) {
                NSIndexPath *p = [anew containsObject:item] ? nil : [self indexPathForItemIdentifier:item];
                if (p) now[[NSIndexPath indexPathForItem:i inSection:s]] = p;
                i++;
            }
        }
        [v sow_reloadKeeping:^NSIndexPath *(NSIndexPath *p) { return now[p]; }];
    }
    if (done) done();
}

- (void)applySnapshot:(id)snapshot animatingDifferences:(BOOL)animate {
    [self applySnapshot:snapshot animatingDifferences:animate completion:nil];
}

- (void)applySnapshotUsingReloadData:(id)snapshot {
    [self applySnapshotUsingReloadData:snapshot completion:nil];
}

- (void)applySnapshotUsingReloadData:(id)snapshot completion:(void (^)(void))done {
    self.sowSnapshot = plain(snapshot);
    NSCollectionView *v = self.sowView;
    if ((id)v.dataSource == self) [v reloadData];
    if (done) done();
}

- (id)sowSection:(NSInteger)i {
    NSArray *s = [self.sowSnapshot sectionIdentifiers];
    return i >= 0 && i < s.count ? s[i] : nil;
}

- (id)itemIdentifierForIndexPath:(NSIndexPath *)p {
    id s = [self sowSection:p.section];
    NSArray *a = s ? [self.sowSnapshot itemIdentifiersInSectionWithIdentifier:s] : nil;
    return p.item < a.count ? a[p.item] : nil;
}

- (NSIndexPath *)indexPathForItemIdentifier:(id)item {
    NSArray *sections = [self.sowSnapshot sectionIdentifiers];
    for (NSUInteger i = 0; i < sections.count; i++) {
        NSUInteger n = [[self.sowSnapshot itemIdentifiersInSectionWithIdentifier:sections[i]] indexOfObject:item];
        if (n != NSNotFound) return [NSIndexPath indexPathForItem:n inSection:i];
    }
    return nil;
}

- (NSInteger)numberOfSectionsInCollectionView:(NSCollectionView *)v {
    return [self.sowSnapshot numberOfSections];
}

- (NSInteger)collectionView:(NSCollectionView *)v numberOfItemsInSection:(NSInteger)i {
    id s = [self sowSection:i];
    return s ? [self.sowSnapshot numberOfItemsInSection:s] : 0;
}

- (NSCollectionViewItem *)collectionView:(NSCollectionView *)v itemForRepresentedObjectAtIndexPath:(NSIndexPath *)p {
    return ((ItemProvider)self.sowItems)(v, p, [self itemIdentifierForIndexPath:p]);
}

- (NSView *)collectionView:(NSCollectionView *)v
    viewForSupplementaryElementOfKind:(NSString *)kind
                          atIndexPath:(NSIndexPath *)p {
    SupplementaryProvider f = self.supplementaryViewProvider;
    return (f ? f(v, kind, p) : nil) ?: [[NSView new] autorelease];
}

@end
