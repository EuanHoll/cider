// Safari's WebKit in a small program: its Networking process is started by launchd and answers a question. With an
// address: a web view without a window loads that page, in WebKit's WebContent process, and tells what it says (or
// what a script answers): webkit [address [script]]
#import <Foundation/Foundation.h>
#include <dlfcn.h>

static BOOL wait_for(volatile BOOL *done) {
    for (NSDate *end = [NSDate dateWithTimeIntervalSinceNow:25]; !*done && [end timeIntervalSinceNow] > 0;)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    return *done;
}
@interface NSObject (WK)
+ (id)nonPersistentDataStore;
+ (id)allWebsiteDataTypes;
- (void)fetchDataRecordsOfTypes:(id)t completionHandler:(void (^)(NSArray *))h;
- (id)httpCookieStore;
- (void)setCookie:(id)c completionHandler:(void (^)(void))h;
- (void)getAllCookies:(void (^)(NSArray *))h;
- (id)initWithFrame:(CGRect)r configuration:(id)c;
- (void)setNavigationDelegate:(id)d;
- (id)preferences;
- (void)_setExtensibleSSOEnabled:(BOOL)y;
- (NSURL *)URL;
- (id)loadRequest:(id)r;
- (void)evaluateJavaScript:(id)s completionHandler:(void (^)(id, NSError *))h;
- (void)setWebsiteDataStore:(id)s;
@end

@interface Watcher : NSObject {
@public
    BOOL done;
    NSError *error;
}
@end

@implementation Watcher

// Without it WebKit would ask services that are not there
- (void)webView:(id)v decidePolicyForNavigationAction:(id)a decisionHandler:(void (^)(NSInteger))h {
    h(1);
}

- (void)webView:(id)v didStartProvisionalNavigation:(id)n {
    printf("started\n");
}

- (void)webView:(id)v didCommitNavigation:(id)n {
    printf("the page arrives: %s\n", [[[v URL] absoluteString] UTF8String]);
}

- (void)webView:(id)v didFinishNavigation:(id)n {
    printf("finished\n");
    done = YES;
}

- (void)webView:(id)v didFailNavigation:(id)n withError:(NSError *)e {
    error = [e retain];
    done = YES;
}

- (void)webView:(id)v didFailProvisionalNavigation:(id)n withError:(NSError *)e {
    error = [e retain];
    done = YES;
}

- (void)webViewWebContentProcessDidTerminate:(id)v {
    printf("the WebContent process ended\n");
    done = YES;
}

@end

static int show(id store, const char *url, const char *script) {
    id c = [[NSClassFromString(@"WKWebViewConfiguration") new] autorelease];
    [c setWebsiteDataStore:store];
    [[c preferences] _setExtensibleSSOEnabled:NO];
    Watcher *w = [Watcher new];
    id v = [[NSClassFromString(@"WKWebView") alloc] initWithFrame:CGRectMake(0, 0, 800, 600) configuration:c];
    [v setNavigationDelegate:w];
    printf("there is a web view\n");
    [v loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@(url)]]];
    if (!wait_for(&w->done)) {
        printf("the page does not finish loading\n");
        return 1;
    }
    if (w->error) {
        printf("%s\n", w->error.description.UTF8String);
        return 1;
    }
    __block BOOL done = NO;
    __block int bad = 1;
    [v evaluateJavaScript:
            script ? @(script)
                   : @"document.title + ' | ' + document.body.innerText.length + ' letters | ' + navigator.userAgent"
        completionHandler:^(id r, NSError *e) {
            printf("page: %s\n", (r ? [r description] : e.description).UTF8String);
            bad = !r;
            done = YES;
        }];
    if (!wait_for(&done)) printf("no answer from the page\n");
    return bad;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, 0, _IONBF, 0);
        if (!dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW)) {
            printf("dlopen: %s\n", dlerror());
            return 1;
        }
        // No window here, so no window server either: AppKit then has no screens, as in a macOS service
        void (*deny)(int) = (void (*)(int))dlsym(RTLD_DEFAULT, "CGSSetDenyWindowServerConnections");
        if (deny)
            deny(1);
        else
            printf("no CGSSetDenyWindowServerConnections\n");
        id store = [NSClassFromString(@"WKWebsiteDataStore") nonPersistentDataStore];
        printf("WebKit is loaded\n");
        __block BOOL done = NO;
        __block NSUInteger n = 99;
        id cookie = [NSHTTPCookie cookieWithProperties:@{
            NSHTTPCookieName : @"a",
            NSHTTPCookieValue : @"b",
            NSHTTPCookieDomain : @"example.com",
            NSHTTPCookiePath : @"/"
        }];
        [[store httpCookieStore] setCookie:cookie
                         completionHandler:^{
                             [[store httpCookieStore] getAllCookies:^(NSArray *a) {
                                 n = a.count;
                                 done = YES;
                             }];
                         }];
        if (!wait_for(&done)) {
            printf("no answer from the Networking process\n");
            return 1;
        }
        printf("the Networking process keeps %d cookie\n", (int)n);
        return n != 1 || argc > 1 && show(store, argv[1], argv[2]);
    }
}
