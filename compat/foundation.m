// Foundation additions Safari expects from macOS.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <string.h>

@implementation NSUserDefaults (SafariOnWindows)
// WebKit's open-source headers describe this as the user's language in HTTP form, e.g. "en-gb".
+ (NSString *)_web_preferredLanguageCode {
    NSString *l = [[NSLocale preferredLanguages] firstObject];
    return [[(l ?: @"en") stringByReplacingOccurrencesOfString:@"_" withString:@"-"] lowercaseString];
}
@end

@implementation NSFileManager (SafariOnWindows)
- (NSURL *)homeDirectoryForUser:(NSString *)user {
    NSString *home = NSHomeDirectoryForUser(user);
    return home ? [NSURL fileURLWithPath:home isDirectory:YES] : nil;
}
@end

// Safari uses dispatch queues as dictionary keys, so they must support copying. A queue is immutable: a copy is itself.
static id SOWCopyIsRetain(id self, SEL _cmd, NSZone *z) { return [self retain]; }
// Darling counts the return value as argument 0 in these private methods, and its own Foundation allows for that.
// Everyone else (WebKit's remote objects) counts like -getArgumentTypeAtIndex:.
@interface NSMethodSignature (SOW)
- (NSMethodSignature *)_signatureForBlockAtArgumentIndex:(NSUInteger)i;
- (Class)_classForObjectAtArgumentIndex:(NSUInteger)i;
@end
static NSMethodSignature *(*blockSignature)(id, SEL, NSUInteger); static Class (*objectClass)(id, SEL, NSUInteger);
static BOOL fromFoundation(const void *caller) { Dl_info i; return dladdr(caller, &i) && strstr(i.dli_fname, "/Foundation.framework/"); }
static NSMethodSignature *SOWBlockSignature(id self, SEL _cmd, NSUInteger i) {
    return blockSignature(self, _cmd, fromFoundation(__builtin_return_address(0)) ? i : i + 1);
}
static Class SOWObjectClass(id self, SEL _cmd, NSUInteger i) {
    if (fromFoundation(__builtin_return_address(0))) return objectClass(self, _cmd, i);
    const char *type = [self getArgumentTypeAtIndex:i]; if (strncmp(type, "@\"", 2)) return Nil;
    char name[256]; size_t n = strcspn(type + 2, "\"<"); if (!n || n >= sizeof name) return Nil;
    memcpy(name, type + 2, n); name[n] = 0; return objc_getClass(name);
}
static void replace(Class c, SEL s, IMP new, void *old) { Method m = class_getInstanceMethod(c, s); if (m) *(IMP *)old = method_setImplementation(m, new); }

__attribute__((constructor)) static void SOWInstallFoundation(void) {
    replace([NSMethodSignature class], @selector(_signatureForBlockAtArgumentIndex:), (IMP)SOWBlockSignature, &blockSignature);
    replace([NSMethodSignature class], @selector(_classForObjectAtArgumentIndex:), (IMP)SOWObjectClass, &objectClass);
    class_addMethod(objc_getClass("OS_object"), @selector(copyWithZone:), (IMP)SOWCopyIsRetain, "@@:^{_NSZone=}");
}
