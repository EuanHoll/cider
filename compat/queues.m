// Now and then Safari ended at its start. It looks for extensions several times in a row, each time with a new
// "discoveryQueue" that it suspends and a block in the background resumes. When a block came later than the next
// search, it found the wrong queue, and libdispatch ends a program that lets go of a suspended queue or resumes one
// twice. On a Mac those blocks are quick enough; here the next search waits for the one before.
#import "sow.h"
#include <dispatch/dispatch.h>
#include <unistd.h>

static size_t place; // where a queue keeps its state; the nine highest bits say suspended or inactive

static BOOL suspended(id q) { return *(volatile uint64_t *)((char *)q + place) >> 55 != 0; }

static void settle(id self) {
    for (Class c = object_getClass(self); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned n;
        Ivar *v = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *type = ivar_getTypeEncoding(v[i]);
            if (!type || type[0] != '@' || !strstr(ivar_getName(v[i]) ?: "", "ueue")) continue;
            id q = object_getIvar(self, v[i]);
            if ([q isKindOfClass:objc_getClass("OS_dispatch_queue")]) {
                for (int k = 0; k < 2000 && suspended(q); k++)
                    usleep(500);
            }
        }
        free(v);
    }
}

#define WAITING(name)                   \
    static void (*old_##name)(id, SEL); \
    static void name(id self, SEL s) {  \
        @synchronized(self) {           \
            settle(self);               \
            old_##name(self, s);        \
        }                               \
    }

WAITING(discover) WAITING(block) __attribute__((constructor)) static void start(void) {
    Method a = class_getInstanceMethod(objc_getClass("WBSExtensionsController"),
                                       sel_getUid("_beginExtensionDiscovery")),
           b = class_getInstanceMethod(objc_getClass("SFContentBlockerManager"),
                                       sel_getUid("_findContentBlockerAppExtensions"));
    if (!a && !b) return;
    dispatch_queue_t q = dispatch_queue_create("sow.probe", NULL);
    uint64_t before[12];
    memcpy(before, q, sizeof before);
    dispatch_suspend(q);
    for (size_t i = 2; i < 12; i++) {
        if (!(before[i] >> 55) && ((uint64_t *)q)[i] >> 55) {
            place = i * 8;
            break;
        }
    }
    dispatch_resume(q);
    dispatch_release(q);
    if (!place) return;
    if (a) old_discover = (void *)method_setImplementation(a, (IMP)discover);
    if (b) old_block = (void *)method_setImplementation(b, (IMP)block);
}
