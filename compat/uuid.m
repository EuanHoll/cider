// A string that is no UUID gives nil. Darling returns an object without a value, which crashes when it is released.
#import "sow.h"
static id (*old)(NSUUID *, SEL, NSString *);

static id fromString(NSUUID *self, SEL s, NSString *text) {
    uuid_t bytes;
    if (text && !uuid_parse(text.UTF8String ?: "", bytes)) return old(self, s, text);
    [[self init] release];
    return nil;
}

__attribute__((constructor)) static void install(void) {
    Method m = class_getInstanceMethod(objc_getClass("__NSConcreteUUID"), @selector(initWithUUIDString:));
    if (m) *(IMP *)&old = method_setImplementation(m, (IMP)fromString);
}
