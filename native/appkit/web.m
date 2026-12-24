// A window with a web view that loads the address given: web [address [seconds]]. Says what happens on stdout.
#import <AppKit/AppKit.h>

@interface NSObject (WK)
- (id)initWithFrame:(NSRect)r configuration:(id)c;
- (void)setNavigationDelegate:(id)d;
- (id)loadRequest:(id)r;
- (id)preferences;
- (void)_setExtensibleSSOEnabled:(BOOL)y;
@end

@interface Page : NSObject <NSApplicationDelegate> {
@public
    NSString *address;
    NSWindow *w;
    id view;
}
@end

@implementation Page

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    w = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, 1000, 700)
                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                              NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                      backing:NSBackingStoreBuffered
                                        defer:NO];
    // There is no sign-on service to ask
    id c = [[NSClassFromString(@"WKWebViewConfiguration") new] autorelease];
    [[c preferences] _setExtensibleSSOEnabled:NO];
    view = [[NSClassFromString(@"WKWebView") alloc] initWithFrame:[[w contentView] bounds] configuration:c];
    [view setNavigationDelegate:(id)self];
    [view setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [w setTitle:address];
    [[w contentView] addSubview:view];
    [w makeFirstResponder:view];
    [w makeKeyAndOrderFront:nil];
    printf("ready\n");
    [view loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:address]]];
}

- (void)webView:(id)v decidePolicyForNavigationAction:(id)a decisionHandler:(void (^)(NSInteger))h {
    h(1);
}

- (void)webView:(id)v didFinishNavigation:(id)n {
    printf("finished\n");
}

- (void)webView:(id)v didFailNavigation:(id)n withError:(NSError *)e {
    printf("failed: %s\n", [[e description] UTF8String]);
}

- (void)webView:(id)v didFailProvisionalNavigation:(id)n withError:(NSError *)e {
    printf("failed: %s\n", [[e description] UTF8String]);
}

- (void)webViewWebContentProcessDidTerminate:(id)v {
    printf("the WebContent process ended\n");
}

@end

int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, 0, _IONBF, 0);
        [NSClassFromString(@"WKWebView") class];
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        Page *p = [Page new];
        p->address = argc > 1 ? @(argv[1]) : @"https://example.com";
        [NSApp setDelegate:p];
        if (argc > 2) [NSApp performSelector:@selector(terminate:) withObject:nil afterDelay:atof(argv[2])];
        [NSApp run];
    }
}
