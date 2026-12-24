// A connection that was kept open may be gone when it is used again: servers and routers drop them without a word.
// macOS then asks once more over a new one. curl does so in some of these cases, not when sending fails or within
// HTTP/2, so after a pause a page could say that the server "unexpectedly dropped the connection". Only what may be
// asked twice (GET, HEAD), and only if no answer had begun.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

enum {
    CURLE_HTTP2 = 16,
    CURLE_GOT_NOTHING = 52,
    CURLE_SEND_ERROR = 55,
    CURLE_RECV_ERROR = 56,
    CURLE_HTTP2_STREAM = 92
};

typedef int CURLcode;

@interface NSURLSessionTask (SOWRetries)
- (void)_releaseEasy;
- (void)_startTransferWithRequest:(NSURLRequest *)q;
@end
static ptrdiff_t statusAt, finishedAt;
static char triesKey;
static void (*old_done)(NSURLSessionTask *, SEL, CURLcode);

static void done(NSURLSessionTask *self, SEL s, CURLcode code) {
    if (code == CURLE_SEND_ERROR || code == CURLE_RECV_ERROR || code == CURLE_GOT_NOTHING || code == CURLE_HTTP2 ||
        code == CURLE_HTTP2_STREAM) {
        NSURLRequest *q = [[self.currentRequest retain] autorelease];
        int tries = [objc_getAssociatedObject(self, &triesKey) intValue];
        char *me = (char *)self;
        BOOL plain = [@[ @"GET", @"HEAD" ] containsObject:q.HTTPMethod.uppercaseString ?: @"GET"] &&
                     !q.HTTPBody.length && !q.HTTPBodyStream;
        if (plain && tries < 2 && !*(NSInteger *)(me + statusAt) && !*(BOOL *)(me + finishedAt)) {
            objc_setAssociatedObject(self, &triesKey, @(tries + 1), OBJC_ASSOCIATION_RETAIN);
            if (getenv("SOW_RETRIES")) fprintf(stderr, "[retries] %d again\n", code);
            [self _releaseEasy];
            return [self _startTransferWithRequest:q];
        }
    }
    old_done(self, s, code);
}

__attribute__((constructor)) static void install(void) {
    Class c = objc_getClass("__NSCFURLSessionDataTask");
    Method m = class_getInstanceMethod(c, sel_registerName("_curlTransferDidCompleteWithCode:"));
    Ivar status = class_getInstanceVariable(c, "_pendingStatusCode"),
         finished = class_getInstanceVariable(c, "_finished");
    if (!m || !status || !finished || !class_getInstanceMethod(c, @selector(_releaseEasy)) ||
        !class_getInstanceMethod(c, @selector(_startTransferWithRequest:)))
        return;
    statusAt = ivar_getOffset(status);
    finishedAt = ivar_getOffset(finished);
    old_done = (void *)method_setImplementation(m, (IMP)done);
}
