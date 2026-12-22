// Debug aid: log every Objective-C message Safari sends after a chosen method starts, using the runtime's own logger.
// SOW_TRACE="-[BrowserViewController initWithFoo:]"  ->  /tmp/msgSends-<pid>. Works for up to 4 integer/pointer arguments.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

extern void instrumentObjcMessageSends(BOOL);

__attribute__((constructor)) static void SOWInstallTrace(void) {
    const char *spec = getenv("SOW_TRACE");
    char cls[256], sel[512], kind;
    if (!spec || sscanf(spec, "%c[%255s %511[^]]]", &kind, cls, sel) != 3) return;
    Class c = objc_getClass(cls);
    if (c && kind == '+') c = object_getClass((id)c);
    SEL s = sel_registerName(sel);
    Method m = class_getInstanceMethod(c, s);
    if (!m) { fprintf(stderr, "[sow] cannot trace %s\n", spec); return; }
    typedef id (*Fn)(id, SEL, void *, void *, void *, void *);
    Fn original = (Fn)method_getImplementation(m);
    IMP hook = imp_implementationWithBlock(^id(id self, void *a, void *b, void *c, void *d) {
        fprintf(stderr, "[sow] tracing %s\n", spec);
        instrumentObjcMessageSends(YES);
        id r = original(self, s, a, b, c, d);
        instrumentObjcMessageSends(NO);
        fprintf(stderr, "[sow] %s returned %p\n", spec, (void *)r);
        return r;
    });
    class_replaceMethod(c, s, hook, method_getTypeEncoding(m));
}
