// NSCollectionViewCompositionalLayout: Darling keeps the settings and places nothing. Safari's row of background
// pictures (start page, Edit) stayed empty.
#import "sow.h"
static const void *Made = &Made;

@interface SOWContainer : NSObject <NSCollectionLayoutContainer, NSCollectionLayoutEnvironment> {
@public
    NSSize size;
}
@end

@implementation SOWContainer

- (NSSize)contentSize {
    return size;
}

- (NSSize)effectiveContentSize {
    return size;
}

- (NSDirectionalEdgeInsets)contentInsets {
    return NSDirectionalEdgeInsetsMake(0, 0, 0, 0);
}

- (NSDirectionalEdgeInsets)effectiveContentInsets {
    return NSDirectionalEdgeInsetsMake(0, 0, 0, 0);
}

- (id<NSCollectionLayoutContainer>)container {
    return self;
}

@end

// What one pass places, for the size of the view that it was made for.
@interface SOWPlaces : NSObject {
@public
    NSMutableDictionary *items;
    NSSize content, view;
}
@end

@implementation SOWPlaces

- (id)init {
    if ((self = [super init])) {
        items = [NSMutableDictionary new];
    }
    return self;
}

- (void)dealloc {
    [items release];
    [super dealloc];
}

@end

static CGFloat length(NSCollectionLayoutDimension *d, NSSize in) {
    return d.isFractionalWidth ? d.dimension * in.width : d.isFractionalHeight ? d.dimension * in.height : d.dimension;
}

static NSSize sizeOf(NSCollectionLayoutItem *i, NSSize in) {
    return NSMakeSize(length(i.layoutSize.widthDimension, in), length(i.layoutSize.heightDimension, in));
}

static NSRect inset(NSRect r, NSDirectionalEdgeInsets e) {
    return NSMakeRect(r.origin.x + e.leading, r.origin.y + e.top, MAX(0, r.size.width - e.leading - e.trailing),
                      MAX(0, r.size.height - e.top - e.bottom));
}

// Fills one group with the next items. A list of subitems repeats as long as there is room for the next one, a count
// is divided evenly.
static void fill(NSCollectionLayoutGroup *g, NSRect r, NSInteger section, NSInteger *next, NSInteger count,
                 SOWPlaces *to) {
    r = inset(r, g.contentInsets);
    BOOL down = [[g valueForKey:@"_vertical"] boolValue];
    NSInteger n = [[g valueForKey:@"_count"] integerValue];
    NSArray *subs = g.subitems;
    if (!subs.count) return;
    CGFloat gap = g.interItemSpacing.spacing, room = down ? r.size.height : r.size.width, at = 0;
    for (NSInteger i = 0; *next < count && (!n || i < n); i++) {
        NSCollectionLayoutItem *item = subs[i % subs.count];
        NSSize s = sizeOf(item, r.size);
        CGFloat *along = down ? &s.height : &s.width;
        if (n) *along = (room - gap * (n - 1)) / n;
        if (*along <= 0 || (i && at + *along > room + .5)) break;
        NSRect f = down ? NSMakeRect(r.origin.x, r.origin.y + at, s.width, s.height)
                        : NSMakeRect(r.origin.x + at, r.origin.y, s.width, s.height);
        at += *along + gap;
        if ([item isKindOfClass:[NSCollectionLayoutGroup class]]) {
            fill((id)item, f, section, next, count, to);
            continue;
        }
        NSIndexPath *p = [NSIndexPath indexPathForItem:(*next)++ inSection:section];
        NSCollectionViewLayoutAttributes *a = [NSCollectionViewLayoutAttributes layoutAttributesForItemWithIndexPath:p];
        a.frame = inset(f, item.contentInsets);
        to->items[p] = a;
    }
}

@implementation NSCollectionViewCompositionalLayout (SOWPlaces)

- (NSSize)sow_view {
    NSCollectionView *v = self.collectionView;
    return v.enclosingScrollView ? v.enclosingScrollView.contentView.bounds.size : v.bounds.size;
}

- (SOWPlaces *)sow_places {
    SOWPlaces *p = objc_getAssociatedObject(self, Made);
    if (!p) {
        [self prepareLayout];
        p = objc_getAssociatedObject(self, Made);
    }
    return p;
}

- (void)invalidateLayout {
    objc_setAssociatedObject(self, Made, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [super invalidateLayout];
}

- (void)invalidateLayoutWithContext:(NSCollectionViewLayoutInvalidationContext *)c {
    objc_setAssociatedObject(self, Made, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [super invalidateLayoutWithContext:c];
}

- (BOOL)shouldInvalidateLayoutForBoundsChange:(NSRect)b {
    SOWPlaces *p = objc_getAssociatedObject(self, Made);
    return !p || !NSEqualSizes(p->view, [self sow_view]);
}

- (void)prepareLayout {
    [super prepareLayout];
    NSCollectionView *v = self.collectionView;
    SOWPlaces *to = [[SOWPlaces new] autorelease];
    to->view = [self sow_view];
    BOOL across = self.configuration.scrollDirection == NSCollectionViewScrollDirectionHorizontal;
    SOWContainer *room = [[SOWContainer new] autorelease];
    room->size = to->view;
    NSCollectionLayoutSection * (^provider)(NSInteger, id) = [self valueForKey:@"_sectionProvider"];
    CGFloat at = 0;
    NSInteger sections = v.numberOfSections;
    for (NSInteger s = 0; s < sections; s++) {
        NSCollectionLayoutSection *section = provider ? provider(s, room) : [self valueForKey:@"_section"];
        if (!section) continue;
        NSCollectionLayoutGroup *group = [section valueForKey:@"_group"];
        NSDirectionalEdgeInsets e = section.contentInsets;
        NSSize in = inset((NSRect){NSZeroPoint, to->view}, e).size, one = sizeOf(group, in);
        if (getenv("SOW_LAYOUT")) {
            NSLog(@"layout: section %ld of %ld, %ld items, view %@, across %d, insets %g %g %g %g, group %@ %@ spacing "
                  @"%g, between %g, orthogonal %ld, boundary %@, decoration %@, sections %g",
                  (long)s, (long)sections, (long)[v numberOfItemsInSection:s], NSStringFromSize(to->view), across,
                  e.top, e.leading, e.bottom, e.trailing, group.visualDescription, NSStringFromSize(one),
                  group.interItemSpacing.spacing, section.interGroupSpacing, (long)section.orthogonalScrollingBehavior,
                  section.boundarySupplementaryItems, section.decorationItems, self.configuration.interSectionSpacing);
        }
        NSInteger next = 0, count = [v numberOfItemsInSection:s];
        CGFloat start = at += across ? e.leading : e.top;
        while (next < count) {
            NSInteger before = next;
            if (at > start) at += section.interGroupSpacing;
            fill(group,
                 across ? NSMakeRect(at, e.top, one.width, one.height)
                        : NSMakeRect(e.leading, at, one.width, one.height),
                 s, &next, count, to);
            if (next == before) break;
            at += across ? one.width : one.height;
        }
        at += across ? e.trailing : e.bottom;
        if (s + 1 < sections) at += self.configuration.interSectionSpacing;
    }
    to->content = across ? NSMakeSize(at, to->view.height) : NSMakeSize(to->view.width, at);
    objc_setAssociatedObject(self, Made, to, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (NSSize)collectionViewContentSize {
    return [self sow_places]->content;
}

- (NSCollectionViewLayoutAttributes *)layoutAttributesForItemAtIndexPath:(NSIndexPath *)p {
    return p ? [self sow_places]->items[p] : nil;
}

- (NSArray *)layoutAttributesForElementsInRect:(NSRect)r {
    NSMutableArray *found = [NSMutableArray array];
    for (NSCollectionViewLayoutAttributes *a in [self sow_places]->items.allValues)
        if (NSIntersectsRect(a.frame, r)) [found addObject:a];
    return found;
}

@end

// Darling makes the list as wide as what shows of it, unless a flow layout goes sideways: nothing could be scrolled.
static void (*old_setSize)(NSCollectionView *, SEL, NSSize);

static void setSize(NSCollectionView *self, SEL s, NSSize z) {
    NSCollectionViewCompositionalLayout *l = (id)self.collectionViewLayout;
    NSClipView *c = (id)self.superview;
    if ([l isKindOfClass:[NSCollectionViewCompositionalLayout class]] &&
        l.configuration.scrollDirection == NSCollectionViewScrollDirectionHorizontal &&
        [c isKindOfClass:[NSClipView class]])
        z.width = MAX(l.collectionViewContentSize.width, NSWidth(c.bounds));
    old_setSize(self, s, z);
}

// A new frame was told to the layout twice, by setFrame: and by the setFrameSize: that it calls, and each time
// Safari's start page worked out all its sections.
static void (*old_setFrame)(NSCollectionView *, SEL, NSRect), (*old_will)(NSCollectionView *, SEL, NSSize);
static NSCollectionView *placing;
static NSSize told;

static void setWhole(NSCollectionView *self, SEL s, NSRect r) {
    NSCollectionView *before = placing;
    NSSize size = told;
    placing = nil;
    @try {
        old_setFrame(self, s, r);
    } @finally {
        placing = before;
        told = size;
    }
}

static void will(NSCollectionView *self, SEL s, NSSize z) {
    if (placing == self && NSEqualSizes(told, z)) return;
    old_will(self, s, z);
    placing = self;
    told = z;
}

__attribute__((constructor)) static void install(void) {
    Method m = class_getInstanceMethod([NSCollectionView class], @selector(setFrameSize:)),
           f = class_getInstanceMethod([NSCollectionView class], @selector(setFrame:)),
           w = class_getInstanceMethod([NSCollectionView class], sel_registerName("_willChangeToSize:"));
    if (m) old_setSize = (void *)method_setImplementation(m, (IMP)setSize);
    if (f && w) {
        old_setFrame = (void *)method_setImplementation(f, (IMP)setWhole);
        old_will = (void *)method_setImplementation(w, (IMP)will);
    }
}
