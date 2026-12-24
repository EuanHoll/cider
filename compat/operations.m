// Darling's NSOperationQueue forgets a finished operation 6 ms late, and a queue that runs one at a time starts the
// next only then. NSURLSession hands over each 16 kB on such a queue, so pages came in with about 1 MB/s. Here it is
// forgotten at once.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

@interface NSOperationQueue (SOWForget)
- (void)_removeFinishedOperation:(id)operation;
@end

static void (*observe)(id, SEL, NSString *, id, NSDictionary *, void *);
static Ivar queue_of;

static void observe_and_forget(id self, SEL s, NSString *key, id object, NSDictionary *change, void *context) {
    if (![key isEqualToString:@"isFinished"]) {
        observe(self, s, key, object, change, context);
        return;
    }
    [self retain];
    NSOperationQueue *queue = [object_getIvar(self, queue_of) retain];
    observe(self, s, key, object, change, context);
    // The block keeps self
    if (queue) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [queue _removeFinishedOperation:self];
            [queue release];
        });
    }
    [self release];
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("_NSOperationInternal");
    queue_of = class_getInstanceVariable(c, "_queue");
    Method m = class_getInstanceMethod(c, @selector(observeValueForKeyPath:ofObject:change:context:));
    if (queue_of && m) observe = (void *)method_setImplementation(m, (IMP)observe_and_forget);
}
