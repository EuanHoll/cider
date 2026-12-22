// WebKit's network process passes a copy of the Launch Services database to each page process, which waits for it.
// Darling has no such database, so pass an empty one.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <xpc/xpc.h>

static id sharedContext(id self, SEL _cmd) { static id c; static dispatch_once_t once; dispatch_once(&once, ^{ c = class_createInstance(self, 0); }); return c; }
static void getDatabase(id self, SEL _cmd, void (^completion)(xpc_object_t, NSError *)) {
    xpc_object_t d = xpc_dictionary_create(NULL, NULL, 0); completion(d, nil); xpc_release(d);
}
static void observeChange(id self, SEL _cmd, xpc_object_t change) {}
static id addObserver(id self, SEL _cmd, void (^observer)(xpc_object_t)) { getDatabase(self, _cmd, ^(xpc_object_t d, NSError *e) { observer(d); }); return [[NSObject new] autorelease]; }

__attribute__((constructor)) static void SOWInstallLaunchServices(void) {
    Class c = objc_getClass("LSDatabaseContext"); if (!c) return;
    class_replaceMethod(object_getClass((id)c), sel_registerName("sharedDatabaseContext"), (IMP)sharedContext, "@@:");
    class_replaceMethod(c, sel_registerName("getSystemContentDatabaseObject4WebKit:"), (IMP)getDatabase, "v@:@?");
    class_replaceMethod(c, sel_registerName("observeDatabaseChange4WebKit:"), (IMP)observeChange, "v@:@");
    class_replaceMethod(c, sel_registerName("addDatabaseChangeObserver4WebKit:"), (IMP)addObserver, "@@:@?");
    class_replaceMethod(c, sel_registerName("removeDatabaseChangeObserver4WebKit:"), (IMP)observeChange, "v@:@");
}

// Safari is the only browser here, so it is the default one; otherwise it keeps offering to become it.
extern CFURLRef LSCopyDefaultApplicationURLForURL(CFURLRef, UInt32, CFErrorRef *);
static CFURLRef defaultApplication(CFURLRef url, UInt32 roles, CFErrorRef *error) {
    NSString *scheme = [[(NSURL *)url scheme] lowercaseString];
    if ([scheme isEqual:@"http"] || [scheme isEqual:@"https"]) return CFBundleCopyBundleURL(CFBundleGetMainBundle());
    return LSCopyDefaultApplicationURLForURL(url, roles, error);
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *n, *o; } iDefault = { (void *)defaultApplication, (void *)LSCopyDefaultApplicationURLForURL };
