// The private classes behind a classic Mac settings window. Safari subclasses both and reads these fields directly.
// The methods are in compat/preferences.m, which can use AppKit's headers.
@interface NSPreferences : NSObject {
@public
    id _preferencesPanel, _currentModule, _preferenceTitles, _preferenceModules;
}
@end

@implementation NSPreferences
@end

@interface NSPreferencesModule : NSObject {
@public
    id _preferencesView;
}
@end

@implementation NSPreferencesModule
@end

// Safari calls these around creating its settings window. Darling's versions stop the app.
PROVIDE_C(void, beginPreferences, "__nsBeginNSPSupport", (void)) {}

PROVIDE_C(void, endPreferences, "__nsEndNSPSupport", (void)) {}

// The Swift form of an NSDiffableDataSourceSnapshot: the same sections and items, copied with Darling's own Swift
// methods.
@interface Snapshot : NSObject
- (id)sectionIdentifiers;
- (id)itemIdentifiersInSectionWithIdentifier:(id)s;
- (long)count;
- (id)objectAtIndex:(long)i;
+ (id)arrayWithObject:(id)o;
@end
IMPORT(void, snapshotInit, "$s6AppKit28NSDiffableDataSourceSnapshotVACyxq_GycfC",
       (INDIRECT void *out, long S, long I, long hashS, long hashI))

// Four or more are passed in memory
IMPORT(struct r2, snapshotType, "$s6AppKit28NSDiffableDataSourceSnapshotVMa", (long request, long *arguments))
IMPORT(void, snapshotSections, "$s6AppKit28NSDiffableDataSourceSnapshotV14appendSectionsyySayxGF",
       (void *sections, long type, CONTEXT void *self))
IMPORT(void, snapshotItems, "$s6AppKit28NSDiffableDataSourceSnapshotV11appendItems_9toSectionySayq_G_xSgtF",
       (void *items, void *section, long type, CONTEXT void *self))
IMPORT(void *, bridgeArray, "$sSa10FoundationE36_unconditionallyBridgeFromObjectiveCySayxGSo7NSArrayCSgFZ",
       (id array, long element))
IMPORT(struct r2, optionalType, "$sSqMa", (long request, long wrapped))
extern void swift_bridgeObjectRelease(void *) __attribute__((weak_import));
extern id objc_getClass(const char *);

PROVIDE(void, bridgeSnapshot,
        "_$s6AppKit28NSDiffableDataSourceSnapshotV36_unconditionallyBridgeFromObjectiveCyACyxq_GSoABCSgFZ",
        (INDIRECT void *out, Snapshot *from, long S, long I, long hashS, long hashI)) {
    snapshotInit(out, S, I, hashS, hashI);
    if (!from) return;
    long arguments[] = {S, I, hashS, hashI}, type = snapshotType(0, arguments).a;
    Snapshot *sections = [from sectionIdentifiers];
    // "no section" (add to the last one) is the empty case of an optional section
    void *none = __builtin_alloca(swiftSize(optionalType(0, S).a) + 16);
    ((void (*)(void *, unsigned, unsigned, long))((void ***)S)[-1][7])(none, 1, 1, S);
    for (long i = 0; i < [sections count]; i++) {
        id section = [sections objectAtIndex:i];
        void *one = bridgeArray([objc_getClass("NSArray") arrayWithObject:section], S);
        snapshotSections(one, type, out);
        swift_bridgeObjectRelease(one);
        void *items = bridgeArray([from itemIdentifiersInSectionWithIdentifier:section], I);
        snapshotItems(items, none, type, out);
        swift_bridgeObjectRelease(items);
    }
}
