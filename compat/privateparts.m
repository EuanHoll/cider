// Private parts of AppKit that Safari asks for by name.
#import <objc/message.h>
#import "sow.h"

// Safari asks views for private parts of the Mac's AppKit by name (the sidebar: "_topPocket" of a scroll view). A
// name that Darling does not have ended the program, and with the sidebar or vertical tabs switched on every start
// after it. Private names now give nothing, with a line in the log.
static id noPart(id self, SEL s, NSString *key) {
    if (![key hasPrefix:@"_"]) {
        struct objc_super up = {self, [NSObject class]};
        return ((id (*)(struct objc_super *, SEL, id))objc_msgSendSuper)(&up, s, key);
    }
    static NSMutableSet *told;
    @synchronized([NSResponder class]) {
        if (!told) told = [NSMutableSet new];
        NSString *n = [NSString stringWithFormat:@"%s.%@", object_getClassName(self), key];
        if (![told containsObject:n]) {
            [told addObject:n];
            fprintf(stderr, "[gap] no part %s\n", n.UTF8String);
        }
    }
    return nil;
}

static void noPlace(id self, SEL s, id value, NSString *key) {
    if (![key hasPrefix:@"_"]) {
        struct objc_super up = {self, [NSObject class]};
        ((void (*)(struct objc_super *, SEL, id, id))objc_msgSendSuper)(&up, s, value, key);
        return;
    }
    noPart(self, s, key);
}

__attribute__((constructor)) static void installParts(void) {
    Class all[] = {objc_getClass("NSResponder"), objc_getClass("NSCell"), objc_getClass("NSMenu"),
                   objc_getClass("NSMenuItem")};
    for (int i = 0; i < 4; i++) {
        if (all[i]) {
            class_addMethod(all[i], sel_registerName("valueForUndefinedKey:"), (IMP)noPart, "@24@0:8@16");
            class_addMethod(all[i], sel_registerName("setValue:forUndefinedKey:"), (IMP)noPlace, "v32@0:8@16@24");
        }
    }
}
