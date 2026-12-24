// WebKit asks RunningBoard to keep its processes awake while a page is visible. Nothing here ever puts them to sleep,
// so every request succeeds; when one fails, WebKit treats the page as being in the background and stops drawing it.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
static const char kValid;

static BOOL acquire(id self, SEL _cmd, NSError **error) {
    objc_setAssociatedObject(self, &kValid, @YES, OBJC_ASSOCIATION_RETAIN);
    if (error) *error = nil;
    return YES;
}

static void acquireLater(id self, SEL _cmd, id handler) { acquire(self, _cmd, NULL); }

static BOOL isValid(id self, SEL _cmd) { return objc_getAssociatedObject(self, &kValid) != nil; }

static void invalidate(id self, SEL _cmd) { objc_setAssociatedObject(self, &kValid, nil, OBJC_ASSOCIATION_RETAIN); }

static void observe(id self, SEL _cmd, id observer) {}

__attribute__((constructor)) static void SOWInstallRunningBoard(void) {
    Class c = objc_getClass("RBSAssertion");
    if (!c) return;
    class_replaceMethod(c, sel_registerName("acquireWithError:"), (IMP)acquire, "c@:^@");
    class_replaceMethod(c, sel_registerName("acquireWithInvalidationHandler:"), (IMP)acquireLater, "v@:@?");
    class_replaceMethod(c, sel_registerName("isValid"), (IMP)isValid, "c@:");
    class_replaceMethod(c, sel_registerName("invalidate"), (IMP)invalidate, "v@:");
    class_replaceMethod(c, sel_registerName("addObserver:"), (IMP)observe, "v@:@");
    class_replaceMethod(c, sel_registerName("removeObserver:"), (IMP)observe, "v@:@");
}
