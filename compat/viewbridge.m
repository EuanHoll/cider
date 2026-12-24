// ViewBridge's NSXPCSharedListener: several named listeners share one XPC service.
// The service's own listener only hands out the endpoint of the listener a client names.
#include "interpose.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import "sow.h"

@protocol SOWNamedListeners
- (void)endpointNamed:(NSString *)name reply:(void (^)(NSXPCListenerEndpoint *))reply;
@end

@interface SOWListenerHub : NSObject <SOWNamedListeners, NSXPCListenerDelegate> {
    NSMutableDictionary *listeners;
}
@end

@implementation SOWListenerHub

+ (SOWListenerHub *)hub {
    static SOWListenerHub *h;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        h = [self new];
        h->listeners = [NSMutableDictionary new];
    });
    return h;
}

- (void)add:(NSXPCListener *)l named:(NSString *)n {
    @synchronized(self) {
        listeners[n] = l;
    }
}

- (void)resume {
    @synchronized(self) {
        [listeners.allValues makeObjectsPerformSelector:@selector(resume)];
    }
}

- (void)endpointNamed:(NSString *)name reply:(void (^)(NSXPCListenerEndpoint *))reply {
    NSXPCListener *l;
    @synchronized(self) {
        l = [[listeners[name] retain] autorelease];
    }
    reply(l.endpoint);
}

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)c {
    c.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(SOWNamedListeners)];
    c.exportedObject = self;
    [c resume];
    return YES;
}

@end

static id sharedServiceListener(id self, SEL _cmd) {
    static id l;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ l = class_createInstance(self, 0); });
    return l;
}

static void addListener(id self, SEL _cmd, NSXPCListener *l, NSString *name) {
    [[SOWListenerHub hub] add:l named:name];
}

static void addDelegate(id self, SEL _cmd, id delegate) {}

static void resume(id self, SEL _cmd) {
    NSXPCListener *l = [NSXPCListener serviceListener];
    l.delegate = [SOWListenerHub hub];
    [[SOWListenerHub hub] resume];
    [l resume];
}

static void connectToService(id self, SEL _cmd, NSString *service, NSString *name, dispatch_queue_t queue,
                             void (^completion)(NSXPCConnection *, NSError *)) {
    NSXPCConnection *hub = [[NSXPCConnection alloc] initWithServiceName:service];
    __block BOOL done = NO;
    completion = [completion copy];
    if (queue) dispatch_retain(queue);
    void (^finish)(NSXPCConnection *, NSError *) = [^(NSXPCConnection *c, NSError *e) {
        @synchronized(hub) {
            if (done) return;
            done = YES;
        }
        if (e) NSLog(@"[compat] no connection to %@ in %@: %@", name, service, e);
        dispatch_async(queue ?: dispatch_get_main_queue(), ^{
            completion(c, e);
            [hub invalidate];
        });
    } copy];
    hub.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(SOWNamedListeners)];
    [hub resume];
    [[hub remoteObjectProxyWithErrorHandler:^(NSError *e) { finish(nil, e); }]
        endpointNamed:name
                reply:^(NSXPCListenerEndpoint *endpoint) {
                    if (endpoint)
                        finish([[[NSXPCConnection alloc] initWithListenerEndpoint:endpoint] autorelease], nil);
                    else
                        finish(nil, [NSError errorWithDomain:NSCocoaErrorDomain code:4099 userInfo:nil]);
                }];
}

// The main function of a view service, which Safari's sandbox broker is too: it serves its listeners and never
// returns.
extern void *NSViewServiceApplicationMain(void);

static void *serve(void) {
    resume(nil, NULL);
    return NULL;
}

// Its application object only has to keep the run loop going: these services show nothing here.
@interface SOWServiceApplication : NSObject
@end

@implementation SOWServiceApplication

- (void)run {
    for (;;)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate distantFuture]];
}

@end

static id serviceApplication(id self, SEL _cmd) {
    static id a;
    if (!a) NSApp = a = [SOWServiceApplication new];
    return a;
}

INTERPOSE(serve, NSViewServiceApplicationMain);

__attribute__((constructor)) static void SOWInstallViewBridge(void) {
    Class c = objc_getClass("NSXPCSharedListener");
    if (!c) return;
    Class m = object_getClass((id)c);
    class_replaceMethod(m, sel_registerName("sharedServiceListener"), (IMP)sharedServiceListener, "@@:");
    class_replaceMethod(object_getClass(objc_getClass("NSViewServiceApplication")),
                        sel_registerName("sharedApplication"), (IMP)serviceApplication, "@@:");
    class_replaceMethod(m, sel_registerName("connectToService:listener:queue:completion:"), (IMP)connectToService,
                        "v@:@@@@?");
    class_replaceMethod(c, sel_registerName("addListener:withName:"), (IMP)addListener, "v@:@@");
    class_replaceMethod(c, sel_registerName("addDelegate:"), (IMP)addDelegate, "v@:@");
    class_replaceMethod(c, sel_registerName("resume"), (IMP)resume, "v@:");
}
