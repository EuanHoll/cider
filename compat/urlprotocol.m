// NSURLSession with NSURLProtocol classes. Darling's session knows http and https only and ignores its
// configuration's protocolClasses, which is how WebKit's network process passes safari-resource: requests (Safari's
// error pages) back to Safari.
#import "sow.h"
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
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
@interface SOWProtocolLoad : NSObject <NSURLProtocolClient> {
@public
    NSURLSessionTask *task;
    NSURLProtocol *protocol;
    NSURLResponse *response;
    NSMutableData *data;
    BOOL over;
}
@end

@implementation SOWProtocolLoad

- (void)dealloc {
    [task release];
    [response release];
    [data release];
    [super dealloc];
}

- (void)done {
    [protocol stopLoading];
    [protocol autorelease];
    protocol = nil;
}

- (BOOL)end {
    BOOL first = !over;
    over = YES;
    return first && task.state == NSURLSessionTaskStateRunning;
}

- (void)deliver {
    if (data.length) [task _deliverData:data];
    [task _finishWithError:nil];
}

- (void)URLProtocol:(NSURLProtocol *)p wasRedirectedToRequest:(NSURLRequest *)r redirectResponse:(NSURLResponse *)o {
    [self URLProtocol:p
        didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorUnsupportedURL userInfo:nil]];
}

- (void)URLProtocol:(NSURLProtocol *)p cachedResponseIsValid:(NSCachedURLResponse *)c {
}

- (void)URLProtocol:(NSURLProtocol *)p
    didReceiveResponse:(NSURLResponse *)r
    cacheStoragePolicy:(NSURLCacheStoragePolicy)c {
    [r retain];
    [response release];
    response = r;
}

- (void)URLProtocol:(NSURLProtocol *)p didLoadData:(NSData *)d {
    if (!data) data = [NSMutableData new];
    [data appendData:d];
}

- (void)URLProtocol:(NSURLProtocol *)p didFailWithError:(NSError *)e {
    if ([self end]) [task _finishWithError:e];
    [self done];
}

- (void)URLProtocol:(NSURLProtocol *)p didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)c {
    [[c sender] cancelAuthenticationChallenge:c];
}

- (void)URLProtocol:(NSURLProtocol *)p didCancelAuthenticationChallenge:(NSURLAuthenticationChallenge *)c {
}

- (void)URLProtocolDidFinishLoading:(NSURLProtocol *)p {
    if ([self end]) {
        BOOL asks = [task.delegate ?: [[task valueForKey:@"session"] delegate]
                        respondsToSelector:@selector(URLSession:dataTask:didReceiveResponse:completionHandler:)] &&
                    ![task valueForKey:@"completionHandler"];
        // The rest follows when the delegate has said yes
        if (asks) objc_setAssociatedObject(task, @selector(deliver), self, OBJC_ASSOCIATION_RETAIN);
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

// Pages and pictures from the user's disk (file:), which Darling's session calls an invalid address. Whether a page
// may have the file, WebKit has asked before it comes here.
@interface NSURLFileTypeMappings : NSObject

// filetypes.m
+ (id)sharedMappings;
- (NSString *)MIMETypeForExtension:(NSString *)e;
@end

static NSString *kind_of(NSString *path) {
    NSString *e = path.pathExtension.lowercaseString;
    return !e.length ? @"text/plain" : [[objc_getClass("NSURLFileTypeMappings") sharedMappings] MIMETypeForExtension:e] ?: @"application/octet-stream";
}

static void from_disk(NSURLSessionTask *self, NSURLRequest *r) {
    [self _setCurrentRequest:r];
    SOWProtocolLoad *l = [SOWProtocolLoad new];
    l->task = [self retain];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSString *path = r.URL.path;
            NSError *e = nil;
            BOOL folder = NO, there = [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&folder];
            NSData *d = there && !folder ? [NSData dataWithContentsOfFile:path options:0 error:&e] : nil;
            if (!d) {
                NSInteger code = folder  ? NSURLErrorFileIsDirectory
                                 : there ? NSURLErrorNoPermissionsToReadFile
                                         : NSURLErrorFileDoesNotExist;
                [l URLProtocol:nil
                    didFailWithError:[NSError errorWithDomain:NSURLErrorDomain
                                                         code:code
                                                     userInfo:@{NSURLErrorFailingURLErrorKey : r.URL}]];
            } else {
                NSURLResponse *o = [[[NSURLResponse alloc] initWithURL:r.URL
                                                              MIMEType:kind_of(path)
                                                 expectedContentLength:d.length
                                                      textEncodingName:nil] autorelease];
                [l URLProtocol:nil didReceiveResponse:o cacheStoragePolicy:NSURLCacheStorageNotAllowed];
                [l URLProtocol:nil didLoadData:d];
                [l URLProtocolDidFinishLoading:nil];
            }
            [l release];
        }
    });
}

static void (*old_start)(id, SEL, NSURLRequest *);

static void start(NSURLSessionTask *self, SEL s, NSURLRequest *r) {
    NSString *scheme = r.URL.scheme.lowercaseString;
    if ([scheme isEqual:@"file"]) {
        from_disk(self, r);
        return;
    }
    if (![scheme isEqual:@"http"] && ![scheme isEqual:@"https"]) {
        for (Class c in [[self _configuration].protocolClasses ?: @[]
                 arrayByAddingObjectsFromArray:[NSURLProtocol _registeredClasses]]) {
            if ([c canInitWithRequest:r]) {
                [self _setCurrentRequest:r];
                SOWProtocolLoad *l = [SOWProtocolLoad new];
                l->task = [self retain];
                dispatch_async(dispatch_get_main_queue(), ^{ // a protocol may count on its thread's run loop
                    l->protocol = [[c alloc] initWithRequest:[c canonicalRequestForRequest:r]
                                              cachedResponse:nil
                                                      client:l];
                    [l->protocol startLoading];
                    [l release]; // the protocol keeps its client
                });
                return;
            }
        }
    }
    old_start(self, s, r);
}

// NSURLConnection with a protocol class: Darling makes its object, never starts it, and asks the site instead. So
// Safari's Reader (safari-reader://site/page) got the site's redirect to https, which WebKit declines, and Darling's
// network code ended Safari at that.
@interface SOWConnectionLoad : NSObject <NSURLProtocolClient> {
@public
    NSURLConnection *connection;
    id delegate;
    NSURLRequest *request;
    Class kind;
    NSURLProtocol *protocol;
    BOOL started, over;
}
@end

@implementation SOWConnectionLoad // belongs to its connection, which stays while it loads

- (void)dealloc {
    [request release];
    [super dealloc];
}

- (void)start {
    if (started) return;
    started = YES;
    [connection retain];
    [delegate retain];
    protocol = [[kind alloc] initWithRequest:[kind canonicalRequestForRequest:request] cachedResponse:nil client:self];
    [protocol startLoading];
}

- (void)end {
    if (over || !started) {
        over = YES;
        return;
    }
    over = YES;
    [[self retain] autorelease];
    [protocol stopLoading];
    [protocol autorelease];
    protocol = nil;
    [delegate autorelease];
    [connection autorelease];
}

- (BOOL)tells:(SEL)s {
    return !over && [delegate respondsToSelector:s];
}

- (void)URLProtocol:(NSURLProtocol *)p wasRedirectedToRequest:(NSURLRequest *)r redirectResponse:(NSURLResponse *)o {
    if ([self tells:@selector(connection:willSendRequest:redirectResponse:)])
        [delegate connection:connection willSendRequest:r redirectResponse:o];
}

- (void)URLProtocol:(NSURLProtocol *)p cachedResponseIsValid:(NSCachedURLResponse *)c {
}

- (void)URLProtocol:(NSURLProtocol *)p
    didReceiveResponse:(NSURLResponse *)r
    cacheStoragePolicy:(NSURLCacheStoragePolicy)c {
    if ([self tells:@selector(connection:didReceiveResponse:)]) [delegate connection:connection didReceiveResponse:r];
}

- (void)URLProtocol:(NSURLProtocol *)p didLoadData:(NSData *)d {
    if ([self tells:@selector(connection:didReceiveData:)]) [delegate connection:connection didReceiveData:d];
}

- (void)URLProtocol:(NSURLProtocol *)p didFailWithError:(NSError *)e {
    if ([self tells:@selector(connection:didFailWithError:)]) [delegate connection:connection didFailWithError:e];
    [self end];
}

- (void)URLProtocolDidFinishLoading:(NSURLProtocol *)p {
    if ([self tells:@selector(connectionDidFinishLoading:)]) [delegate connectionDidFinishLoading:connection];
    [self end];
}

- (void)URLProtocol:(NSURLProtocol *)p didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)c {
    [[c sender] cancelAuthenticationChallenge:c];
}

- (void)URLProtocol:(NSURLProtocol *)p didCancelAuthenticationChallenge:(NSURLAuthenticationChallenge *)c {
}

@end

static char loadKey;
static id (*old_connect)(id, SEL, NSURLRequest *, id, BOOL);

static id connect(NSURLConnection *self, SEL s, NSURLRequest *r, id delegate, BOOL now) {
    NSString *scheme = r.URL.scheme.lowercaseString;
    Class kind = Nil;
    if (scheme && ![@[ @"http", @"https", @"file", @"data" ] containsObject:scheme]) {
        for (Class c in [NSURLProtocol _registeredClasses]) {
            if ([c canInitWithRequest:r]) {
                kind = c;
                break;
            }
        }
    }
    if (!kind) return old_connect(self, s, r, delegate, now);
    SOWConnectionLoad *l = [[SOWConnectionLoad new] autorelease];
    l->connection = self;
    l->delegate = delegate;
    l->request = [r copy];
    l->kind = kind;
    objc_setAssociatedObject(self, &loadKey, l, OBJC_ASSOCIATION_RETAIN);
    if (now) [l start];
    return self;
}

static void (*old_go)(id, SEL), (*old_stop)(id, SEL);

static void go(id self, SEL s) {
    SOWConnectionLoad *l = objc_getAssociatedObject(self, &loadKey);
    if (l)
        [l start];
    else
        old_go(self, s);
}

static void stop(id self, SEL s) {
    SOWConnectionLoad *l = objc_getAssociatedObject(self, &loadKey);
    if (l)
        [l end];
    else
        old_stop(self, s);
}

static id (*old_original)(id, SEL), (*old_current)(id, SEL);

static id original(id self, SEL s) {
    SOWConnectionLoad *l = objc_getAssociatedObject(self, &loadKey);
    return l ? l->request : old_original(self, s);
}

static id current(id self, SEL s) {
    SOWConnectionLoad *l = objc_getAssociatedObject(self, &loadKey);
    return l ? l->request : old_current(self, s);
}

// With a protocol class registered Darling says that nothing else can be loaded, not even https; Safari then leaves
// out "Open Link in New Tab".
static BOOL (*old_canHandle)(id, SEL, NSURLRequest *);

static BOOL canHandle(id self, SEL s, NSURLRequest *r) {
    return [@[ @"http", @"https", @"file", @"data", @"blob" ] containsObject:r.URL.scheme.lowercaseString ?: @""] ||
           old_canHandle(self, s, r);
}

__attribute__((constructor)) static void install(void) {
    old_canHandle = (void *)method_setImplementation(
        class_getClassMethod([NSURLConnection class], @selector(canHandleRequest:)), (IMP)canHandle);
    REPLACE("NSURLConnection", "initWithRequest:delegate:startImmediately:", connect);
    REPLACE("NSURLConnection", "start", go);
    REPLACE("NSURLConnection", "cancel", stop);
    REPLACE("NSURLConnection", "originalRequest", original);
    REPLACE("NSURLConnection", "currentRequest", current);
    REPLACE("__NSCFURLSessionDataTask", "_startTransferWithRequest:", start);
    REPLACE("__NSCFURLSessionDataTask", "_applyDisposition:", disposition);
}
