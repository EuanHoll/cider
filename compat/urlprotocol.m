// NSURLSession with NSURLProtocol classes. Darling's session knows http and https only and ignores its configuration's protocolClasses,
// which is how WebKit's network process passes safari-resource: requests (Safari's error pages) back to Safari.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#define REPLACE(c, s, f) do { Method m = class_getInstanceMethod(objc_getClass(c), sel_registerName(s)); if (m) old_##f = (void *)method_setImplementation(m, (IMP)f); } while (0)

@interface NSURLSessionTask (SOWPrivate)
- (NSURLSessionConfiguration *)_configuration;
- (void)_setCurrentRequest:(NSURLRequest *)r;
- (void)_deliverResponse:(NSURLResponse *)r;
- (void)_deliverData:(NSData *)d;
- (void)_finishWithError:(NSError *)e;
@end
@interface NSURLProtocol (SOWPrivate)
+ (NSArray *)_registeredClasses;
@end

// Gathers what a protocol object loads, and hands it to the task once it is complete.
@interface SOWProtocolLoad : NSObject <NSURLProtocolClient> { @public NSURLSessionTask *task; NSURLProtocol *protocol; NSURLResponse *response; NSMutableData *data; BOOL over; } @end
@implementation SOWProtocolLoad
- (void)dealloc { [task release]; [response release]; [data release]; [super dealloc]; }
- (void)done { [protocol stopLoading]; [protocol autorelease]; protocol = nil; }
- (BOOL)end { BOOL first = !over; over = YES; return first && task.state == NSURLSessionTaskStateRunning; }
- (void)deliver { if (data.length) [task _deliverData:data]; [task _finishWithError:nil]; }
- (void)URLProtocol:(NSURLProtocol *)p wasRedirectedToRequest:(NSURLRequest *)r redirectResponse:(NSURLResponse *)o { [self URLProtocol:p didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorUnsupportedURL userInfo:nil]]; }
- (void)URLProtocol:(NSURLProtocol *)p cachedResponseIsValid:(NSCachedURLResponse *)c {}
- (void)URLProtocol:(NSURLProtocol *)p didReceiveResponse:(NSURLResponse *)r cacheStoragePolicy:(NSURLCacheStoragePolicy)c { [r retain]; [response release]; response = r; }
- (void)URLProtocol:(NSURLProtocol *)p didLoadData:(NSData *)d { if (!data) data = [NSMutableData new]; [data appendData:d]; }
- (void)URLProtocol:(NSURLProtocol *)p didFailWithError:(NSError *)e { if ([self end]) [task _finishWithError:e]; [self done]; }
- (void)URLProtocol:(NSURLProtocol *)p didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)c { [[c sender] cancelAuthenticationChallenge:c]; }
- (void)URLProtocol:(NSURLProtocol *)p didCancelAuthenticationChallenge:(NSURLAuthenticationChallenge *)c {}
- (void)URLProtocolDidFinishLoading:(NSURLProtocol *)p {
    if ([self end]) {
        BOOL asks = [task.delegate ?: [[task valueForKey:@"session"] delegate] respondsToSelector:@selector(URLSession:dataTask:didReceiveResponse:completionHandler:)] && ![task valueForKey:@"completionHandler"];
        if (asks) objc_setAssociatedObject(task, @selector(deliver), self, OBJC_ASSOCIATION_RETAIN); // the rest follows when the delegate has said yes
        [task _deliverResponse:response];
        if (!asks) [self deliver];
    }
    [self done];
}
@end

static void (*old_disposition)(id, SEL, NSInteger);
static void disposition(NSURLSessionTask *self, SEL s, NSInteger d) {
    old_disposition(self, s, d);
    SOWProtocolLoad *l = [[objc_getAssociatedObject(self, @selector(deliver)) retain] autorelease];
    if (!l) return;
    objc_setAssociatedObject(self, @selector(deliver), nil, OBJC_ASSOCIATION_RETAIN);
    if (d != NSURLSessionResponseCancel) [l deliver];
}

static void (*old_start)(id, SEL, NSURLRequest *);
static void start(NSURLSessionTask *self, SEL s, NSURLRequest *r) {
    NSString *scheme = r.URL.scheme.lowercaseString;
    if (![scheme isEqual:@"http"] && ![scheme isEqual:@"https"])
        for (Class c in [[self _configuration].protocolClasses ?: @[] arrayByAddingObjectsFromArray:[NSURLProtocol _registeredClasses]]) if ([c canInitWithRequest:r]) {
            [self _setCurrentRequest:r];
            SOWProtocolLoad *l = [SOWProtocolLoad new]; l->task = [self retain];
            dispatch_async(dispatch_get_main_queue(), ^{ // a protocol may count on its thread's run loop
                l->protocol = [[c alloc] initWithRequest:[c canonicalRequestForRequest:r] cachedResponse:nil client:l];
                [l->protocol startLoading];
                [l release]; // the protocol keeps its client
            });
            return;
        }
    old_start(self, s, r);
}

// With a protocol class registered Darling says that nothing else can be loaded, not even https; Safari then leaves out "Open Link in New Tab".
static BOOL (*old_canHandle)(id, SEL, NSURLRequest *);
static BOOL canHandle(id self, SEL s, NSURLRequest *r) { return [@[@"http", @"https", @"file", @"data", @"blob"] containsObject:r.URL.scheme.lowercaseString ?: @""] || old_canHandle(self, s, r); }

__attribute__((constructor)) static void install(void) {
    old_canHandle = (void *)method_setImplementation(class_getClassMethod([NSURLConnection class], @selector(canHandleRequest:)), (IMP)canHandle);
    REPLACE("__NSCFURLSessionDataTask", "_startTransferWithRequest:", start);
    REPLACE("__NSCFURLSessionDataTask", "_applyDisposition:", disposition);
}
