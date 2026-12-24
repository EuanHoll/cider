// NSFileCoordinator asks a Mac service whether another program is using a file. There is none here, and Darling waits
// for its answer: a file that was dropped on a page never got there. Windows' programs do not take part anyway, so
// everybody gets their turn at once.
#import "sow.h"

typedef void (^One)(NSURL *);
typedef void (^Two)(NSURL *, NSURL *);

static void one(id self, SEL s, NSURL *u, NSUInteger o, NSError **e, One f) {
    if (e) *e = nil;
    f(u);
}

static void two(id self, SEL s, NSURL *u, NSUInteger o, NSURL *v, NSUInteger q, NSError **e, Two f) {
    if (e) *e = nil;
    f(u, v);
}

static void many(id self, SEL s, NSArray *r, NSUInteger o, NSArray *w, NSUInteger q, NSError **e,
                 void (^f)(void (^)(void))) {
    if (e) *e = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    f(^{ dispatch_semaphore_signal(done); });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    dispatch_release(done);
}

static void intents(id self, SEL s, NSArray *all, NSOperationQueue *q, void (^f)(NSError *)) {
    [q addOperationWithBlock:^{ f(nil); }];
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("NSFileCoordinator");

    struct {
        const char *name;
        IMP f;
    } all[] = {{"coordinateReadingItemAtURL:options:error:byAccessor:", (IMP)one},
               {"coordinateWritingItemAtURL:options:error:byAccessor:", (IMP)one},
               {"coordinateReadingItemAtURL:options:writingItemAtURL:options:error:byAccessor:", (IMP)two},
               {"coordinateWritingItemAtURL:options:writingItemAtURL:options:error:byAccessor:", (IMP)two},
               {"prepareForReadingItemsAtURLs:options:writingItemsAtURLs:options:error:byAccessor:", (IMP)many},
               {"coordinateAccessWithIntents:queue:byAccessor:", (IMP)intents}};

    for (int i = 0; i < 6; i++) {
        Method m = class_getInstanceMethod(c, sel_registerName(all[i].name));
        if (m) method_setImplementation(m, all[i].f);
    }
}
