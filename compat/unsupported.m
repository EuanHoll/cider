// Features that need an Apple service Darling does not have. Safari and WebKit treat a nil object as "not available".
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static id SOWUnavailable(id self, SEL _cmd) { return nil; }
// Called at launch and after every dlopen, because WebKit loads some of these classes when it needs them.
__attribute__((constructor)) void SOWDisableUnsupported(void) {
    static struct { const char *name; bool done; } classes[] = {
        { "WKGroupSessionObserver" },  // SharePlay: waits for sessions through GroupActivities
    };
    for (int i = 0; i < sizeof classes / sizeof *classes; i++) {
        Class c = classes[i].done ? Nil : objc_getClass(classes[i].name);
        if (c) { class_replaceMethod(c, @selector(init), (IMP)SOWUnavailable, "@@:"); classes[i].done = true; }
    }
}
