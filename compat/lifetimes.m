// What keeps objects longer than on a Mac.
// An NSTrackingArea does not keep its owner (Apple's documentation says so; Darling's did). Safari's tabs own areas
// that they are the owner of
// themselves: no closed tab, with its web view and pictures, was ever freed. The areas of tool tips have a helper as
// owner that only they keep. A view controller owns its view and the other objects of its nib, but Darling's does not
// let go of them at its end.
#import "sow.h"
#import <objc/runtime.h>
extern id objc_storeWeakOrNil(id *at, id value), objc_loadWeak(id *at);
extern void objc_destroyWeak(id *at);

@interface SOWWeak : NSObject {
@public
    id to;
}
@end

@implementation SOWWeak

- (void)dealloc {
    objc_destroyWeak(&to);
    [super dealloc];
}

@end

static char key;
static id (*old_make)(id, SEL, NSRect, NSTrackingAreaOptions, id, void *, BOOL, BOOL, BOOL), (*old_owner)(id, SEL);

static id make(id self, SEL s, NSRect r, NSTrackingAreaOptions o, id owner, void *data, BOOL keep, BOOL tip,
               BOOL legacy) {
    if (tip || !owner) return old_make(self, s, r, o, owner, data, keep, tip, legacy);
    SOWWeak *w = [SOWWeak new];
    if (!objc_storeWeakOrNil(&w->to, owner)) {
        [w release];
        return old_make(self, s, r, o, owner, data, keep, tip, legacy);
    }
    if ((self = old_make(self, s, r, o, nil, data, keep, tip, legacy)))
        objc_setAssociatedObject(self, &key, w, OBJC_ASSOCIATION_RETAIN);
    [w release];
    return self;
}

static id owner(id self, SEL s) {
    SOWWeak *w = objc_getAssociatedObject(self, &key);
    return w ? objc_loadWeak(&w->to) : old_owner(self, s);
}

static void (*old_end)(id, SEL);

static void end(NSViewController *self, SEL s) {
    id mine[3];
    const char *names[] = {"_view", "_title", "_representedObject"};
    for (int i = 0; i < 3; i++) {
        Ivar v = class_getInstanceVariable(objc_getClass("NSViewController"), names[i]);
        mine[i] = v ? *(id *)((char *)self + ivar_getOffset(v)) : nil;
    }
    old_end(self, s);
    for (int i = 0; i < 3; i++)
        [mine[i] release];
}

static char nib_key;
static BOOL (*old_nib)(id, SEL, NSString *, NSDictionary *, NSZone *);

static BOOL nib(NSBundle *self, SEL s, NSString *path, NSDictionary *table, NSZone *z) {
    id who = table[NSNibOwner];
    if (![who isKindOfClass:NSViewController.class] || table[NSNibTopLevelObjects])
        return old_nib(self, s, path, table, z);
    NSMutableDictionary *t = [[table mutableCopy] autorelease];
    NSMutableArray *all = [NSMutableArray array];
    t[NSNibTopLevelObjects] = all;
    BOOL ok = old_nib(self, s, path, t, z);
    // They came retained once, for whoever loads a nib
    objc_setAssociatedObject(who, &nib_key, all, OBJC_ASSOCIATION_RETAIN);
    [all makeObjectsPerformSelector:@selector(release)];
    return ok;
}

// A picture drawn by a handler is cached by, among other things, the context it was drawn in. Views draw in a new
// context every time: that never matched, and each entry kept the context with its bitmap, as large as the view. What
// counts of the context is which way up it is.
static id (*old_cached)(id, SEL, NSArray *);
static BOOL (*old_cache)(id, SEL, id, NSArray *, NSUInteger);

static NSArray *plain(NSArray *k) {
    if (![k isKindOfClass:NSArray.class] || k.count < 2 || ![k[1] isKindOfClass:NSGraphicsContext.class]) return k;
    NSMutableArray *m = [[k mutableCopy] autorelease];
    m[1] = @([k[1] isFlipped]);
    return m;
}

static id cached(id self, SEL s, NSArray *k) { return old_cached(self, s, plain(k)); }

static BOOL cache(id self, SEL s, id rep, NSArray *k, NSUInteger cost) {
    return old_cache(self, s, rep, plain(k), cost);
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("NSTrackingArea");
    Method m = class_getInstanceMethod(
               c, sel_registerName("_initWithRect:options:owner:userData:retainUserData:isToolTip:isLegacy:")),
           g = class_getInstanceMethod(c, @selector(owner));
    if (!m || !g) return;
    old_end = (void *)method_setImplementation(
        class_getInstanceMethod(objc_getClass("NSViewController"), @selector(dealloc)), (IMP)end);
    old_make = (void *)method_setImplementation(m, (IMP)make);
    old_owner = (void *)method_setImplementation(g, (IMP)owner);
    old_nib = (void *)method_setImplementation(
        class_getInstanceMethod(NSBundle.class, sel_registerName("_loadNibAtPath:externalNameTable:withZone:")),
        (IMP)nib);
    Class i = objc_getClass("NSImageDrawingCache");
    if (!i) return;
    old_cached = (void *)method_setImplementation(class_getInstanceMethod(i, sel_registerName("representationForKey:")),
                                                  (IMP)cached);
    old_cache = (void *)method_setImplementation(
        class_getInstanceMethod(i, sel_registerName("setRepresentation:forKey:byteCost:")), (IMP)cache);
}
