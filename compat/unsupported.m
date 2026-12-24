// Features that need an Apple service Darling does not have. Safari and WebKit treat a nil object as "not available".
#import <Foundation/Foundation.h>
#include <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>

static id SOWUnavailable(id self, SEL _cmd) { return nil; }

// Vision finds nothing in a picture here, but it has to say so: WebKit looks for QR codes in a picture before it
// shows its context menu.
static char kDone;

static id SOWRequest(id self, SEL s, id done) {
    self = [self init];
    objc_setAssociatedObject(self, &kDone, done, OBJC_ASSOCIATION_COPY);
    return self;
}

static id SOWImage(id self, SEL s, CGImageRef image, id options) { return [self init]; }

static BOOL SOWPerform(id self, SEL s, NSArray *requests, NSError **e) {
    for (id r in requests) {
        void (^done)(id, NSError *) = objc_getAssociatedObject(r, &kDone);
        if (done) done(r, nil);
    }
    return YES;
}

// Called at launch and after every dlopen, because WebKit loads some of these classes when it needs them.
__attribute__((constructor)) void SOWDisableUnsupported(void) {
    static struct {
        const char *name;
        bool done;
    } classes[] = {
        {"WKGroupSessionObserver"}, // SharePlay: waits for sessions through GroupActivities
    };

    for (int i = 0; i < sizeof classes / sizeof *classes; i++) {
        Class c = classes[i].done ? Nil : objc_getClass(classes[i].name);
        if (c) {
            class_replaceMethod(c, @selector(init), (IMP)SOWUnavailable, "@@:");
            classes[i].done = true;
        }
    }
    static bool vision;
    Class request = vision ? Nil : objc_getClass("VNDetectBarcodesRequest"),
          image = objc_getClass("VNImageRequestHandler");
    if (request && image) {
        vision = true;
        class_addMethod(request, sel_registerName("initWithCompletionHandler:"), (IMP)SOWRequest, "@@:@?");
        class_addMethod(image, sel_registerName("initWithCGImage:options:"), (IMP)SOWImage, "@@:^{CGImage=}@");
        class_addMethod(image, sel_registerName("performRequests:error:"), (IMP)SOWPerform, "c@:@^@");
    }
}
