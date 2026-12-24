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

// Safari uses dispatch queues as dictionary keys, so they must support copying. A queue is immutable: a copy is
// itself.
static id SOWCopyIsRetain(id self, SEL _cmd, NSZone *z) { return [self retain]; }

// Darling counts the return value as argument 0 in these private methods, and its own Foundation allows for that.
// Everyone else (WebKit's remote objects) counts like -getArgumentTypeAtIndex:.
@interface NSMethodSignature (SOW)
- (NSMethodSignature *)_signatureForBlockAtArgumentIndex:(NSUInteger)i;
- (Class)_classForObjectAtArgumentIndex:(NSUInteger)i;
@end

static NSMethodSignature *(*blockSignature)(id, SEL, NSUInteger);
static Class (*objectClass)(id, SEL, NSUInteger);

static BOOL fromFoundation(const void *caller) {
    Dl_info i;
    return dladdr(caller, &i) && strstr(i.dli_fname, "/Foundation.framework/");
}

static NSMethodSignature *SOWBlockSignature(id self, SEL _cmd, NSUInteger i) {
    return blockSignature(self, _cmd, fromFoundation(__builtin_return_address(0)) ? i : i + 1);
}

static Class SOWObjectClass(id self, SEL _cmd, NSUInteger i) {
    if (fromFoundation(__builtin_return_address(0))) return objectClass(self, _cmd, i);
    const char *type = [self getArgumentTypeAtIndex:i];
    if (strncmp(type, "@\"", 2)) return Nil;
    char name[256];
    size_t n = strcspn(type + 2, "\"<");
    if (!n || n >= sizeof name) return Nil;
    memcpy(name, type + 2, n);
    name[n] = 0;
    return objc_getClass(name);
}

static void replace(Class c, SEL s, IMP new, void *old) {
    Method m = class_getInstanceMethod(c, s);
    if (m) *(IMP *)old = method_setImplementation(m, new);
}

// Reading a file without a name is an ordinary failure on macOS, not an exception: a failed download has none.
static id (*old_dataOfFile)(id, SEL, NSString *, NSUInteger, NSError **);

static id dataOfFile(id self, SEL s, NSString *path, NSUInteger o, NSError **e) {
    if (path) return old_dataOfFile(self, s, path, o, e);
    if (e) *e = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
    [self release];
    return nil;
}

// safari-resource:/<name> is a file in Safari's own frameworks: its error pages, and their styles, scripts and
// pictures. Safari teaches CFNetwork that kind of URL through a private function that Darling lacks, so both ways of
// loading one are answered here. safari-reader://<the page's address> is always the page around an article in Reader;
// it fetches the article itself. Without this it got the web page again, and never showed.
static NSString *safariResource(NSURL *u) {
    // Whatever page it is for: Safari fills it
    NSString *n = u.path, *f;
    Class c = objc_getClass("BrowserViewController");
    BOOL reader = [u.scheme isEqual:@"safari-reader"];
    if (reader) n = @"Reader.html";
    if (!c || (!reader && ![u.scheme isEqual:@"safari-resource"]) || !n.length || [n rangeOfString:@".."].length)
        return nil;
    for (NSString *path in @[
             [[NSBundle bundleForClass:c] bundlePath],
             [[[[NSBundle bundleForClass:c] bundlePath] stringByDeletingLastPathComponent]
                 stringByAppendingPathComponent:@"SafariShared.framework"]
         ]) {
        NSBundle *b = [NSBundle bundleWithPath:path];
        f = [b.resourcePath stringByAppendingPathComponent:n];
        if ([[NSFileManager defaultManager] fileExistsAtPath:f]) return f;
        if ((f = [b pathForResource:n.lastPathComponent.stringByDeletingPathExtension ofType:n.pathExtension]))
            return f;
    }
    return nil;
}

static id (*old_dataOfURL)(id, SEL, NSURL *, NSUInteger, NSError **);

static id dataOfURL(id self, SEL s, NSURL *u, NSUInteger o, NSError **e) {
    NSString *f = u.isFileURL ? nil : safariResource(u);
    return old_dataOfURL(self, s, f ? [NSURL fileURLWithPath:f] : u, o, e);
}

@interface SOWSafariResource : NSURLProtocol
@end

@implementation SOWSafariResource

+ (BOOL)canInitWithRequest:(NSURLRequest *)r {
    return safariResource(r.URL) != nil;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r {
    return r;
}

- (void)startLoading {
    NSURL *u = self.request.URL;
    NSString *f = safariResource(u), *x = f.pathExtension.lowercaseString;
    NSData *d = [NSData dataWithContentsOfFile:f];
    NSString *type = @{
        @"css" : @"text/css",
        @"js" : @"text/javascript",
        @"html" : @"text/html",
        @"svg" : @"image/svg+xml",
        @"png" : @"image/png",
        @"json" : @"application/json"
    }[x]
                         ?: @"application/octet-stream";
    NSURLResponse *r = [[[NSURLResponse alloc] initWithURL:u
                                                  MIMEType:type
                                     expectedContentLength:d.length
                                          textEncodingName:[type hasPrefix:@"text/"] ? @"utf-8" : nil] autorelease];
    [self.client URLProtocol:self didReceiveResponse:r cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    if (d.length) [self.client URLProtocol:self didLoadData:d];
    [self.client URLProtocolDidFinishLoading:self];
}

- (void)stopLoading {
}

@end

// Seldom, a row of Safari's history has no domain where its query excludes that (cause unknown). Skipping it keeps
// the history service alive.
static void (*old_addToSet)(id, SEL, id);

static void addToSet(id self, SEL s, id o) {
    if (o)
        old_addToSet(self, s, o);
    else
        fprintf(stderr, "[history] nil not added to a set\n");
}

__attribute__((constructor)) static void SOWInstallFoundation(void) {
    replace([NSMethodSignature class], @selector(_signatureForBlockAtArgumentIndex:), (IMP)SOWBlockSignature,
            &blockSignature);
    replace([NSMethodSignature class], @selector(_classForObjectAtArgumentIndex:), (IMP)SOWObjectClass, &objectClass);
    replace([NSData class], @selector(initWithContentsOfFile:options:error:), (IMP)dataOfFile, &old_dataOfFile);
    replace([NSData class], @selector(initWithContentsOfURL:options:error:), (IMP)dataOfURL, &old_dataOfURL);
    [NSURLProtocol registerClass:[SOWSafariResource class]];
    const char *service = getenv("SOW_SERVICE");
    if (service && strstr(service, ".History"))
        replace(object_getClass([NSMutableSet set]), @selector(addObject:), (IMP)addToSet, &old_addToSet);
    class_addMethod(objc_getClass("OS_object"), @selector(copyWithZone:), (IMP)SOWCopyIsRetain, "@@:^{_NSZone=}");
}
